import Foundation

public struct PreviousVersion: Codable, Equatable, Sendable {
    public let id: UUID
    public let documentID: UUID
    public let expiresAt: Date
}

/// All mutations are serialized. The original PDF is immutable for the lifetime of a version.
public actor LibraryStore {
    public nonisolated let root: URL
    private let files = FileManager.default
    private var documentPins: [UUID: Int] = [:]

    public init(root: URL) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Self.recoverReplacement(in: root)
    }

    public func sources(for urls: [URL], classFolder: String) throws -> [SourcePath] {
        let identityURL = root.appendingPathComponent(".source-identities.json")
        var identities = try sourceIdentities(at: identityURL)
        let assignments = Dictionary(uniqueKeysWithValues: identities
            .filter { $0.source.classFolder == classFolder }
            .map { ($0.url, $0.source) })
        let occupiedPaths = Set(identities.map(\.source)).union(try Set(documents().map { $0.source.source }))
        let sources = try ImportSourcePlanner.sources(for: urls, classFolder: classFolder,
                                                       existingAssignments: assignments, occupiedPaths: occupiedPaths)
        for (url, source) in zip(urls, sources) {
            let key = url.standardizedFileURL.absoluteString
            if let index = identities.firstIndex(where: { $0.url == key && $0.source.classFolder == classFolder }) {
                identities[index].source = source
            } else {
                identities.append(SourceIdentity(url: key, source: source))
            }
        }
        try saveSourceIdentities(identities, to: identityURL)
        return sources
    }

    public func source(forInboxURL url: URL, proposed source: SourcePath) throws -> SourcePath {
        let identityURL = root.appendingPathComponent(".source-identities.json")
        var identities = try sourceIdentities(at: identityURL)
        let key = url.standardizedFileURL.absoluteString
        if let existing = identities.first(where: { $0.url == key && $0.source.classFolder == source.classFolder }) {
            return existing.source
        }
        let occupiedPaths = Set(identities.map(\.source)).union(try Set(documents().map { $0.source.source }))
        let assigned = try ImportSourcePlanner.uniqueSource(for: source, occupiedPaths: occupiedPaths)
        identities.append(SourceIdentity(url: key, source: assigned))
        try saveSourceIdentities(identities, to: identityURL)
        return assigned
    }

    /// Marks only imports proved by the app's Files registry or retained loose Inbox identities.
    /// A publication-less Mac v1 document without such proof remains ineligible.
    @discardableResult
    public func recognizeLooseImports(documentIDs: Set<UUID> = []) throws -> [DocumentRecord] {
        let receipts = try sourceIdentities(at: root.appendingPathComponent(".source-identities.json"))
        let sources = Set(receipts.map(\.source))
        var records = try documents()
        for index in records.indices {
            let record = records[index]
            guard record.paperKey == nil, !record.isOutsideDeliveries, !record.isLooseImport else { continue }
            if documentIDs.contains(record.id) || sources.contains(record.source.source) {
                records[index].isLooseImport = true
                try write(records[index])
            }
        }
        return records
    }

    /// Metadata-only move. No original, page manifest, ink or pairing is rewritten.
    @discardableResult
    public func moveDocument(_ id: UUID, to destination: LibraryFolderItem, keepBoth: Bool = false) throws -> DocumentRecord {
        var record = try read(id)
        guard record.canMoveToFolder else { throw LibraryError.invalidDocument }
        let all = try documents()
        guard LibraryFolders.moveDestinations(in: all).contains(where: { $0.id == destination.id }) else { throw LibraryError.invalidPath }
        let oldSource = record.source.source
        let proposed = try SourcePath(classFolder: destination.subject,
                                      relativePath: (destination.path + [oldSource.filename]).joined(separator: "/"))
        guard proposed != oldSource else { return record }
        let others = all.filter { $0.id != id }
        let occupied = Set(others.map { $0.source.source })
            .union(try sourceIdentities(at: root.appendingPathComponent(".source-identities.json")).filter { $0.source != oldSource && $0.relinkedDocument?.documentID != id }.map(\.source))
        func collides(_ candidate: SourcePath) -> Bool {
            occupied.contains { $0.key.caseInsensitiveCompare(candidate.key) == .orderedSame } || others.contains {
                $0.subject == destination.subject && LibraryFolders.folders(of: $0.source) == destination.path &&
                LibraryFolders.ownTitle(of: $0).replacingOccurrences(of: ".pdf", with: "", options: .caseInsensitive)
                    .caseInsensitiveCompare((candidate.filename as NSString).deletingPathExtension) == .orderedSame
            }
        }
        var source = proposed
        if collides(source) {
            guard keepBoth else { throw LibraryError.folderNameCollision }
            var suffix = 2
            let file = oldSource.filename as NSString
            repeat {
                source = try SourcePath(classFolder: destination.subject, relativePath: (destination.path + [file.deletingPathExtension + " (\(suffix))." + file.pathExtension]).joined(separator: "/"))
                suffix += 1
            } while collides(source)
        }
        record.source = try ManifestEntry(source: source, sha256: record.source.sha256, size: record.source.size,
                                          modifiedAt: record.source.modifiedAt)
        if source.filename != oldSource.filename { record.title = source.filename }
        try persistFolderMove(record, from: oldSource)
        return record
    }

    /// Binds the original Inbox receipt to this document, as `relink` does, so retained bytes replay to it.
    private func persistFolderMove(_ record: DocumentRecord, from oldSource: SourcePath) throws {
        let identityURL = root.appendingPathComponent(".source-identities.json")
        var receipts = try sourceIdentities(at: identityURL)
        let indices = receipts.indices.filter { receipts[$0].source == oldSource }
        for index in indices {
            receipts[index].relinkedDocument = RelinkedSource(documentID: record.id, sha256: record.source.sha256)
        }
        // Receipt first: an interrupted move leaves the old location, never a replay that recreates it.
        if !indices.isEmpty { try saveSourceIdentities(receipts, to: identityURL) }
        try write(record)
    }

    public func documents() throws -> [DocumentRecord] {
        try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            .compactMap { url -> DocumentRecord? in
                guard let id = UUID(uuidString: url.lastPathComponent) else { return nil }
                return try read(id)
            }
            .sorted { $0.importedAt == $1.importedAt ? $0.id.uuidString < $1.id.uuidString : $0.importedAt > $1.importedAt }
    }

    public func document(_ id: UUID) throws -> DocumentRecord { try read(id) }

    public func pinDocument(_ id: UUID) throws { _ = try read(id); documentPins[id, default: 0] += 1 }
    public func unpinDocument(_ id: UUID) {
        let remaining = max(0, (documentPins[id] ?? 0) - 1)
        documentPins[id] = remaining == 0 ? nil : remaining
    }

    public func originalURL(documentID: UUID) throws -> URL {
        _ = try read(documentID)
        let url = folder(documentID).appendingPathComponent("original.pdf")
        try Self.requireRegularFile(url)
        return url
    }

    /// An incremental Inbox or Files delivery: a Student copy with no publication record.
    /// Absence of other paths never archives them or infers a rename.
    @discardableResult
    public func importPDF(data: Data, source: SourcePath, pageCount: Int, now: Date = Date()) throws -> DocumentRecord {
        guard pageCount > 0, !data.isEmpty else { throw LibraryError.invalidDocument }
        // A retained Inbox receipt keeps its original path even after a delivery relinks the document.
        // Replaying those exact bytes must not recreate that path or strip the delivered publication record.
        let hash = ContentHash.digest(data)
        if let receipt = try sourceIdentities(at: root.appendingPathComponent(".source-identities.json"))
            .first(where: { $0.source == source && $0.relinkedDocument?.sha256 == hash }),
           let filed = receipt.relinkedDocument {
            return try read(filed.documentID)
        }
        let entry = try ManifestEntry(source: source, sha256: hash, size: Int64(data.count), modifiedAt: now)
        var record = try importPDF(data: data, entry: entry, pageCount: pageCount, now: now)
        if record.paperKey == nil && !record.isGridNotebook && !record.isLooseImport {
            record.isLooseImport = true
            try write(record)
        }
        return record
    }

    /// Files one delivered entry against the current document with the same path and role, using the planner's
    /// same-path rule. It also applies `.importNew` and `.addVersion` actions. Absence of other paths is never
    /// treated as an archive or a rename. A delivered worksheet with ink is refused: only `replaceDocument` with the
    /// Mac's confirmation of that ink changes it (EP245).
    @discardableResult
    public func importPDF(data: Data, entry: ManifestEntry, pageCount: Int, now: Date = Date()) throws -> DocumentRecord {
        try validate(data, entry: entry, pageCount: pageCount)
        guard let existing = try documents().first(where: { $0.status == .current && $0.identity == entry.identity }) else {
            let record = DocumentRecord(source: entry, pageCount: pageCount, importedAt: now)
            try create(record, pdf: data)
            return try refreshedPairs(record.id)
        }
        switch DiffPlanner.action(at: existing, for: entry, retainPreviousUntil: now.addingTimeInterval(DiffPlanner.previousRetention)) {
        case .unchanged: return existing
        case .relink: try relink(documentID: existing.id, entry: entry); return try read(existing.id)
        case .addVersion: return try addVersion(olderDocumentID: existing.id, data: data, entry: entry, pageCount: pageCount, now: now)
        case .replaceAfterBackup: throw LibraryError.inkProtected
        default: return try replaceDocument(existing.id, data: data, entry: entry, pageCount: pageCount, now: now)
        }
    }

    /// Files one PDF from the Mac's Ember Slate Imports folder as a new notebook named after its file: in the library
    /// folder called `offer.folder` (EP242), outside every delivery, or in Imports without one (EP165). A name
    /// already used there gets a ` (2)` suffix, so nothing is replaced.
    @discardableResult
    public func importFromMac(_ offer: ImportOffer, data: Data, pageCount: Int, now: Date = Date()) throws -> DocumentRecord {
        let source = try PDFImport.source(subject: offer.folder ?? PDFImport.importsSubject, folder: [], fileName: offer.name,
                                          existing: try documents())
        let entry = try ManifestEntry(source: source, sha256: .digest(data), size: Int64(data.count), modifiedAt: now)
        guard offer.folder != nil else { return try importPDF(data: data, entry: entry, pageCount: pageCount, now: now) }
        try validate(data, entry: entry, pageCount: pageCount)
        let record = DocumentRecord(source: entry, pageCount: pageCount, importedAt: now, isMacFolderImport: true)
        try create(record, pdf: data)
        return try read(record.id)
    }

    /// Applies `.addVersion`: files the new bytes beside an inked current copy that no delivery brought, which keeps its
    /// ink and bytes and becomes the older version.
    @discardableResult
    public func addVersion(olderDocumentID: UUID, data: Data, entry: ManifestEntry, pageCount: Int, now: Date = Date()) throws -> DocumentRecord {
        try validate(data, entry: entry, pageCount: pageCount)
        var older = try read(olderDocumentID)
        guard older.status == .current, older.identity == entry.identity, !older.isOutsideDeliveries else { throw LibraryError.invalidDocument }
        let record = DocumentRecord(source: entry, pageCount: pageCount, importedAt: now,
                                    title: Self.updatedTitle(entry, date: now), isUpdated: true)
        // If creation fails, the older folder remains readable; roll its badge back when possible.
        older.status = .olderVersion
        try write(older)
        do { try create(record, pdf: data) }
        catch { older.status = .current; try? write(older); throw error }
        return try refreshedPairs(record.id)
    }

    /// Applies `.replace` and `.replaceAfterBackup`: swaps a document's bytes in place, keeping its id and retaining the
    /// previous folder, ink and all, for 30 days or more.
    ///
    /// A document with ink is replaced only when a delivery brought it and `confirmed` proves the Mac holds the very
    /// ink it has now (EP245); ink written since that backup throws `inkChangedSinceBackup` and nothing changes. An
    /// open document is replaced only for a caller that says so with `isOpen`, having stopped its editor's ink first.
    @discardableResult
    public func replaceDocument(_ documentID: UUID, data: Data, entry: ManifestEntry, pageCount: Int,
                                confirmed: ConfirmedInk? = nil, isOpen: Bool = false, now: Date = Date()) throws -> DocumentRecord {
        try validate(data, entry: entry, pageCount: pageCount)
        let existing = try read(documentID)
        guard existing.role == entry.role, existing.status != .olderVersion, !existing.isOutsideDeliveries else { throw LibraryError.invalidDocument }
        guard !existing.hasInk || (confirmed != nil && existing.paperKey != nil) else { throw LibraryError.inkProtected }
        guard documentPins[documentID, default: 0] == 0 || (isOpen && confirmed != nil) else { throw LibraryError.documentInUse }
        if let confirmed { try requireSameInk(documentID, as: confirmed) }
        guard try !documents().contains(where: { $0.id != documentID && $0.status == .current && $0.identity == entry.identity })
        else { throw LibraryError.invalidDocument }
        var record = DocumentRecord(id: documentID, source: entry, pageCount: pageCount, importedAt: now)
        record.clearedLessons = existing.clearedLessons
        try replace(existing, with: record, pdf: data, now: now)
        return try refreshedPairs(documentID)
    }

    // MARK: Ink confirmed by the Mac (EP245)

    /// Everything an update of this document would take away, as it is saved now.
    public func inkSnapshot(documentID: UUID) throws -> InkSnapshot {
        let record = try read(documentID)
        let manifest = try pageManifest(for: record)
        var drawings: [Int: Data] = [:]
        for (index, page) in manifest.pages.enumerated() where page.hasInk {
            if let data = try readInk(documentID, page.id) { drawings[index] = data }
        }
        return try InkSnapshot(record: record, manifest: manifest, drawings: drawings)
    }

    private func requireSameInk(_ documentID: UUID, as confirmed: ConfirmedInk) throws {
        guard confirmed.documentID == documentID, try inkSnapshot(documentID: documentID).hash == confirmed.inkHash
        else { throw LibraryError.inkChangedSinceBackup }
    }

    /// The older versions a changed delivery left beside its current worksheet before EP245, which now go to Archived.
    /// A worksheet imported on the iPad that no delivery ever named keeps its older versions.
    public func olderVersionsToArchive() throws -> [UUID] {
        let documents = try documents()
        let delivered = Set(documents.filter { $0.status == .current && $0.paperKey != nil }.map(\.identity))
        return documents.filter {
            $0.status == .olderVersion && !$0.isOutsideDeliveries && ($0.paperKey != nil || delivered.contains($0.identity))
        }.map(\.id)
    }

    /// When ink was last saved in this document, or nil when it holds none.
    public func lastInkSave(documentID: UUID) throws -> Date? {
        try pageManifest(for: try read(documentID)).pages.filter(\.hasInk).compactMap { inkSaveDate(documentID, $0.id) }.max()
    }

    private func inkSaveDate(_ id: UUID, _ pageID: String) -> Date? {
        try? files.attributesOfItem(atPath: inkURL(id, pageID).path)[.modificationDate] as? Date
    }

    /// Moves an older version to Archived with its ink, once `confirmed` proves the Mac holds that ink too. Nothing is
    /// deleted. An open one waits.
    public func archiveOlderVersion(_ confirmed: ConfirmedInk) throws {
        let record = try read(confirmed.documentID)
        guard record.status == .olderVersion, !record.isOutsideDeliveries else { throw LibraryError.invalidDocument }
        guard documentPins[record.id, default: 0] == 0 else { throw LibraryError.documentInUse }
        try requireSameInk(record.id, as: confirmed)
        try archive(documentID: record.id)
    }

    /// EP249: takes the old ink off the worksheet for its next lesson, once `confirmed` proves the Mac holds all of it.
    /// Every page stays, added ones too, in its place and turned as it was; only ink goes. A page that was changed at or
    /// after `clearInkBefore`, or holds a stroke made then (`newestStroke` reads its date), keeps all its ink.
    ///
    /// The cleared worksheet, with the note that this instruction is done, takes the old one's place in one move, and the
    /// old one is kept aside for 30 days or more, as `replaceDocument` does. An open worksheet is cleared only for a caller
    /// that says so with `isOpen`, having stopped its editor's ink first. Returns whether any ink went.
    @discardableResult
    public func clearInk(for instruction: HomeworkInstruction, _ confirmed: ConfirmedInk, isOpen: Bool = false, now: Date = Date(),
                         newestStroke: @Sendable (Data) throws -> Date?) throws -> Bool {
        let old = try read(confirmed.documentID)
        guard instruction.mayClearInk(of: old, at: now) else { throw LibraryError.invalidDocument }
        guard documentPins[old.id, default: 0] == 0 || isOpen else { throw LibraryError.documentInUse }
        let ink = try inkSnapshot(documentID: old.id)
        guard ink.hash == confirmed.inkHash else { throw LibraryError.inkChangedSinceBackup }
        var manifest = ink.manifest, new = old
        var cleared: [String] = []
        for (index, drawing) in ink.drawings {
            let page = manifest.pages[index]
            // A page whose dates cannot be told keeps its ink.
            guard let changed = inkSaveDate(old.id, page.id), changed < instruction.clearInkBefore,
                  try newestStroke(drawing).map({ $0 < instruction.clearInkBefore }) ?? true else { continue }
            cleared.append(page.id)
            manifest.pages[index].hasInk = false
            if page.isOriginal, let pdfPage = page.pdfPage { new.inkPages.remove(pdfPage) }
        }
        new.clearedLessons = (old.clearedLessons + [instruction.id]).suffix(Self.maximumClearedLessons)
        guard !cleared.isEmpty else {
            try write(new)
            return false
        }
        new.hasInk = manifest.hasTeacherContent
        new.inkClearing = UUID()
        try swap(old.id, now: now) { stage in
            try files.copyItem(at: folder(old.id), to: stage)
            for page in cleared { try files.removeItem(at: stage.appendingPathComponent("ink/\(page).drawing")) }
            try ManifestCodec.encoder().encode(manifest).write(to: stage.appendingPathComponent("pages.json"), options: .atomic)
            try ManifestCodec.encoder().encode(new).write(to: stage.appendingPathComponent("doc.json"), options: .atomic)
        }
        return true
    }

    /// Lessons of the last months; an instruction whose lesson has ended clears nothing anyway.
    private static let maximumClearedLessons = 50

    /// The saved ink of the page at zero-based `page` in reading order (added pages included), if any.
    public func drawing(documentID: UUID, page: Int) throws -> Data? {
        let record = try read(documentID)
        let manifest = try pageManifest(for: record)
        guard manifest.pages.indices.contains(page) else { throw LibraryError.pageOutOfRange }
        return try readInk(documentID, manifest.pages[page].id)
    }

    /// The saved ink of the page with id `pageID`, if any.
    public func drawing(documentID: UUID, pageID: String) throws -> Data? {
        let record = try read(documentID)
        guard try pageManifest(for: record).index(of: pageID) != nil else { throw LibraryError.pageOutOfRange }
        return try readInk(documentID, pageID)
    }

    /// Saves the ink of the page at zero-based `page` in reading order.
    public func saveDrawing(_ data: Data, documentID: UUID, page: Int, hasInk: Bool) throws {
        let manifest = try pageManifest(for: try read(documentID))
        guard manifest.pages.indices.contains(page) else { throw LibraryError.pageOutOfRange }
        try saveDrawing(data, documentID: documentID, pageID: manifest.pages[page].id, hasInk: hasInk)
    }

    /// Saves the ink of the page with id `pageID`. Ink follows the page, wherever it moves in the worksheet. `pdf` is
    /// the PDF version the ink was drawn on, when the caller knows it: ink never lands on another version (EP245), nor on
    /// this one if old ink was cleared since the caller opened it with `inkClearing` (EP249).
    public func saveDrawing(_ data: Data, documentID: UUID, pageID: String, hasInk: Bool, pdf: ContentHash? = nil,
                            inkClearing: UUID? = nil) throws {
        var record = try read(documentID)
        guard pdf == nil || (pdf == record.source.sha256 && inkClearing == record.inkClearing) else { throw LibraryError.worksheetReplaced }
        var manifest = try pageManifest(for: record)
        guard let index = manifest.index(of: pageID) else { throw LibraryError.pageOutOfRange }
        // EP177: a Teacher copy takes ink too, once the teacher flips the worksheet to it. Its pages stay as delivered.
        let entry = manifest.pages[index]
        let url = inkURL(documentID, pageID)
        if files.fileExists(atPath: url.path) { try Self.requireRegularFile(url) }
        // Mark ink before writing. A failed write/crash may overprotect a version, never overwrite its ink.
        if hasInk {
            if !entry.hasInk {
                manifest.pages[index].hasInk = true
                try writePageManifest(manifest, documentID)
            }
            if entry.isOriginal, let pdfPage = entry.pdfPage { record.inkPages.insert(pdfPage) }
            record.hasInk = true
            try write(record)
        }
        try files.createDirectory(at: inkFolder(documentID), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        if !hasInk {
            if entry.hasInk {
                manifest.pages[index].hasInk = false
                try writePageManifest(manifest, documentID)
            }
            if entry.isOriginal, let pdfPage = entry.pdfPage { record.inkPages.remove(pdfPage) }
            record.hasInk = manifest.hasTeacherContent
            try write(record)
        }
    }

    // MARK: Grid notebooks (EP188)

    /// Starts a grid notebook: a new Student document of one page whose `original.pdf` is `pdf`, the one-page A3
    /// squared paper (`GridNotebook.template`) the app draws, filed in `GridNotebook.subject` and named
    /// `GridNotebook.defaultTitle`, or `title` when given, with a ` (2)` suffix when another notebook has that name.
    /// It is flagged `isGridNotebook`, so it stays on the iPad (see `GridNotebook`).
    @discardableResult
    public func createGridNotebook(pdf: Data, title: String? = nil, now: Date = Date()) throws -> DocumentRecord {
        try createNotebook(pdf: pdf, subject: GridNotebook.subject, defaultTitle: GridNotebook.defaultTitle, title: title, now: now)
    }

    /// EP195: starts a Recording Pages worksheet: a grid notebook (iPad only, renamed and deleted from its card) whose
    /// `original.pdf` is `pdf`, the one-page paper `RecordingPages.template` the app draws, filed in
    /// `RecordingPages.subject` and named `RecordingPages.defaultTitle`, or `title` when given, made unique as a grid
    /// notebook's name is. Its subject makes it `isRecordingPages`.
    @discardableResult
    public func createRecordingPages(pdf: Data, title: String? = nil, now: Date = Date()) throws -> DocumentRecord {
        try createNotebook(pdf: pdf, subject: RecordingPages.subject, defaultTitle: RecordingPages.defaultTitle, title: title,
                           now: now)
    }

    private func createNotebook(pdf: Data, subject: String, defaultTitle: String, title: String?, now: Date) throws -> DocumentRecord {
        guard !pdf.isEmpty else { throw LibraryError.invalidDocument }
        let id = UUID()
        let source = try SourcePath(classFolder: subject, relativePath: id.uuidString + ".pdf")
        let entry = try ManifestEntry(source: source, sha256: .digest(pdf), size: Int64(pdf.count), modifiedAt: now)
        let base = title.flatMap(GridNotebook.cleanTitle) ?? defaultTitle
        let record = DocumentRecord(id: id, source: entry, pageCount: 1, importedAt: now,
                                    title: GridNotebook.uniqueTitle(base, existing: try documents()), isGridNotebook: true)
        try create(record, pdf: pdf)
        return try read(id)
    }

    /// Renames grid notebook `documentID`. Only a grid notebook can be renamed: every other document's name comes
    /// from the Mac or its file. Returns the renamed record.
    @discardableResult
    public func renameGridNotebook(_ documentID: UUID, to title: String) throws -> DocumentRecord {
        var record = try read(documentID)
        guard record.isGridNotebook else { throw LibraryError.invalidDocument }
        guard let cleaned = GridNotebook.cleanTitle(title) else { throw LibraryError.invalidDocument }
        guard cleaned != record.title else { return record }
        record.title = GridNotebook.uniqueTitle(cleaned, existing: try documents().filter { $0.id != documentID })
        try write(record)
        return record
    }

    /// Deletes grid notebook `documentID`, its pages and its ink, from the iPad. Only a grid notebook can be deleted,
    /// and not while it is open.
    public func deleteGridNotebook(_ documentID: UUID) throws {
        let record = try read(documentID)
        guard record.isGridNotebook else { throw LibraryError.invalidDocument }
        guard documentPins[documentID, default: 0] == 0 else { throw LibraryError.gridNotebookOpen }
        try files.removeItem(at: folder(documentID))
    }

    // MARK: Pages (EP61)

    /// Every page of the worksheet in reading order: the PDF's own pages and the pages the teacher added. A worksheet
    /// stored before pages could be added is migrated here, on first use.
    public func pageManifest(documentID: UUID) throws -> PageManifest {
        try pageManifest(for: try read(documentID))
    }

    /// Adds a blank page of `template` paper at zero-based `index` (0 puts it first, the page count puts it last).
    /// Only a Student copy takes added pages. Returns the new manifest; the new page is `pages[index]`.
    @discardableResult
    public func insertPage(_ template: PaperTemplate, at index: Int, documentID: UUID) throws -> PageManifest {
        var record = try read(documentID)
        guard record.role == .student else { throw LibraryError.teacherCopyReadOnly }
        var manifest = try pageManifest(for: record)
        guard (0...manifest.count).contains(index) else { throw LibraryError.pageOutOfRange }
        manifest.pages.insert(.template(template), at: index)
        // Protect the worksheet first: a crash in between overprotects it, never lets an update replace it.
        record.hasInk = true
        try write(record)
        try writePageManifest(manifest, documentID)
        return manifest
    }

    /// EP153: Teach. Adds a page of `template` paper at zero-based `index` showing `excerpt`, a part of one of this
    /// worksheet's own PDF pages, with `ink` (a `PKDrawing.dataRepresentation()`, or nil for none) already on it.
    /// Only a Student copy takes one, and an excerpt can only name this worksheet's own PDF, so a Teach page never
    /// holds anything of a Teacher copy. Returns the new manifest; the new page is `pages[index]`.
    @discardableResult
    public func insertPage(_ template: PaperTemplate, excerpt: PageExcerpt, ink: Data?, at index: Int,
                           documentID: UUID) throws -> PageManifest {
        var record = try read(documentID)
        guard record.role == .student else { throw LibraryError.teacherCopyReadOnly }
        var manifest = try pageManifest(for: record)
        guard (0...manifest.count).contains(index) else { throw LibraryError.pageOutOfRange }
        let page = PageEntry(id: UUID().uuidString, pdfPage: nil, template: template, hasInk: ink != nil, excerpt: excerpt)
        var next = manifest
        next.pages.insert(page, at: index)
        guard next.isValid(pdfPageCount: manifest.pages.filter(\.isOriginal).count) else { throw LibraryError.invalidDocument }
        // Protect the worksheet first: a crash in between overprotects it, never lets an update replace it.
        record.hasInk = true
        try write(record)
        // The ink is in place before the manifest names the page, so the page never shows up without it.
        if let ink {
            try files.createDirectory(at: inkFolder(documentID), withIntermediateDirectories: true)
            try ink.write(to: inkURL(documentID, page.id), options: .atomic)
        }
        manifest = next
        try writePageManifest(manifest, documentID)
        return manifest
    }

    /// Copies the page `pageID`, paper and ink, straight after it. Returns the new manifest.
    @discardableResult
    public func duplicatePage(_ pageID: String, documentID: UUID) throws -> PageManifest {
        var record = try read(documentID)
        guard record.role == .student else { throw LibraryError.teacherCopyReadOnly }
        var manifest = try pageManifest(for: record)
        guard let index = manifest.index(of: pageID) else { throw LibraryError.pageOutOfRange }
        let source = manifest.pages[index]
        let copy = PageEntry(id: UUID().uuidString, pdfPage: source.pdfPage, template: source.template, hasInk: source.hasInk,
                             rotation: source.rotation, excerpt: source.excerpt)
        record.hasInk = true
        try write(record)
        // The ink is in place before the manifest names the copy, so the copy never shows up without it.
        if let ink = try readInk(documentID, source.id) {
            try files.createDirectory(at: inkFolder(documentID), withIntermediateDirectories: true)
            try ink.write(to: inkURL(documentID, copy.id), options: .atomic)
        }
        manifest.pages.insert(copy, at: index + 1)
        try writePageManifest(manifest, documentID)
        return manifest
    }

    /// Removes an added page and its ink. The PDF's own pages can never be removed, so a worksheet always keeps a
    /// page, and the last page left is never removed even so (EP192). Only a Student copy has added pages: a Teacher
    /// copy keeps its pages as delivered.
    @discardableResult
    public func removePage(_ pageID: String, documentID: UUID) throws -> PageManifest {
        var record = try read(documentID)
        guard record.role == .student else { throw LibraryError.teacherCopyReadOnly }
        var manifest = try pageManifest(for: record)
        guard let index = manifest.index(of: pageID) else { throw LibraryError.pageOutOfRange }
        guard !manifest.pages[index].isOriginal, manifest.count > 1 else { throw LibraryError.pageNotRemovable }
        manifest.pages.remove(at: index)
        try writePageManifest(manifest, documentID)
        let url = inkURL(documentID, pageID)
        if files.fileExists(atPath: url.path) { try Self.requireRegularFile(url); try files.removeItem(at: url) }
        record.hasInk = manifest.hasTeacherContent
        try write(record)
        return manifest
    }

    /// EP62: bookmarks page `pageID`, or removes its bookmark. Returns the new manifest.
    @discardableResult
    public func setBookmark(_ isBookmarked: Bool, pageID: String, documentID: UUID) throws -> PageManifest {
        let record = try read(documentID)
        guard record.role == .student else { throw LibraryError.teacherCopyReadOnly }
        var manifest = try pageManifest(for: record)
        guard let index = manifest.index(of: pageID) else { throw LibraryError.pageOutOfRange }
        guard manifest.pages[index].isBookmarked != isBookmarked else { return manifest }
        manifest.pages[index].isBookmarked = isBookmarked
        // A bookmark only helps find a page, so it leaves the worksheet's protection as it is.
        try writePageManifest(manifest, documentID)
        return manifest
    }

    /// EP62: turns page `pageID` by `quarterTurns` clockwise (negative turns go counterclockwise). Only `pages.json`
    /// changes: the page's ink stays stored unrotated and turns with the page wherever it is shown, so the rotation
    /// is one atomic write. Returns the new manifest.
    @discardableResult
    public func rotatePage(_ pageID: String, quarterTurns: Int, documentID: UUID) throws -> PageManifest {
        var record = try read(documentID)
        guard record.role == .student else { throw LibraryError.teacherCopyReadOnly }
        var manifest = try pageManifest(for: record)
        guard let index = manifest.index(of: pageID) else { throw LibraryError.pageOutOfRange }
        manifest.pages[index].rotation = PageEntry.rotation(manifest.pages[index].rotation, turnedBy: quarterTurns)
        try commit(manifest, record: &record)
        return manifest
    }

    /// EP62: moves page `pageID` to zero-based `index` in reading order, ink and all. Returns the new manifest.
    @discardableResult
    public func movePage(_ pageID: String, to index: Int, documentID: UUID) throws -> PageManifest {
        var record = try read(documentID)
        guard record.role == .student else { throw LibraryError.teacherCopyReadOnly }
        var manifest = try pageManifest(for: record)
        guard let from = manifest.index(of: pageID), manifest.pages.indices.contains(index) else {
            throw LibraryError.pageOutOfRange
        }
        manifest.pages.insert(manifest.pages.remove(at: from), at: index)
        try commit(manifest, record: &record)
        return manifest
    }

    /// EP62: draws added paper page `pageID` on `template` instead, keeping its ink. The PDF's own pages, and
    /// copies of them, keep their page. Returns the new manifest.
    @discardableResult
    public func changeTemplate(_ pageID: String, to template: PaperTemplate, documentID: UUID) throws -> PageManifest {
        var record = try read(documentID)
        guard record.role == .student else { throw LibraryError.teacherCopyReadOnly }
        var manifest = try pageManifest(for: record)
        guard let index = manifest.index(of: pageID) else { throw LibraryError.pageOutOfRange }
        guard manifest.pages[index].template != nil else { throw LibraryError.pageKeepsItsPaper }
        if let current = manifest.pages[index].template, manifest.pages[index].excerpt != nil,
           current.size != template.size || current.orientation != template.orientation {
            throw LibraryError.pageKeepsItsSize
        }
        manifest.pages[index].template = template
        try commit(manifest, record: &record)
        return manifest
    }

    /// Writes `manifest` with `record.hasInk` kept in step: it is set before a write that makes the layout the
    /// teacher's work, so a crash in between overprotects the worksheet rather than letting an update replace it,
    /// and cleared only after a write that leaves nothing to protect.
    private func commit(_ manifest: PageManifest, record: inout DocumentRecord) throws {
        let protected = manifest.hasTeacherContent
        if protected && !record.hasInk {
            record.hasInk = true
            try write(record)
        }
        try writePageManifest(manifest, record.id)
        if !protected && record.hasInk {
            record.hasInk = false
            try write(record)
        }
    }

    /// The journal of a migration in progress: the moves it makes and the manifest it commits.
    struct PageMigration: Codable, Equatable {
        struct Move: Codable, Equatable { let from: String; let to: String }
        let moves: [Move]
        let manifest: PageManifest
    }

    /// Test hook: called after the journal is written (step 0) and after each ink move (step 1, 2, ...). Throwing
    /// stops the migration there, as a crash would.
    private var migrationFault: (@Sendable (Int) throws -> Void)?
    func setMigrationFault(_ fault: (@Sendable (Int) throws -> Void)?) { migrationFault = fault }

    private func pageManifest(for record: DocumentRecord) throws -> PageManifest {
        let url = pageManifestURL(record.id)
        if files.fileExists(atPath: migrationJournalURL(record.id).path) || !files.fileExists(atPath: url.path) {
            try migratePages(record)
        }
        try Self.requireRegularFile(url)
        let manifest = try ManifestCodec.decoder().decode(PageManifest.self, from: Data(contentsOf: url))
        guard manifest.isValid(pdfPageCount: record.pageCount) else { throw LibraryError.invalidDocument }
        return manifest
    }

    /// Moves `page-<n>.drawing` ink to `ink/pdf-<n>.drawing` and writes `pages.json`, journalled so a crash at any
    /// point resumes on next use with the same moves. Each move is a rename within the folder, so a drawing is
    /// always in exactly one of its two places; `pages.json` is written last and is what marks the work done.
    /// `original.pdf` is never touched.
    private func migratePages(_ record: DocumentRecord) throws {
        let id = record.id
        let journalURL = migrationJournalURL(id)
        let journal: PageMigration
        if files.fileExists(atPath: journalURL.path) {
            try Self.requireRegularFile(journalURL)
            journal = try ManifestCodec.decoder().decode(PageMigration.self, from: Data(contentsOf: journalURL))
            guard journal.manifest.isValid(pdfPageCount: record.pageCount) else { throw LibraryError.invalidDocument }
        } else {
            let moves = (0..<record.pageCount).compactMap { page -> PageMigration.Move? in
                let legacy = "page-\(page).drawing"
                guard files.fileExists(atPath: folder(id).appendingPathComponent(legacy).path) else { return nil }
                return PageMigration.Move(from: legacy, to: "ink/" + PageEntry.originalID(pdfPage: page) + ".drawing")
            }
            journal = PageMigration(moves: moves, manifest: .original(pageCount: record.pageCount, inkPages: record.inkPages))
            try ManifestCodec.encoder().encode(journal).write(to: journalURL, options: .atomic)
        }
        try migrationFault?(0)
        try files.createDirectory(at: inkFolder(id), withIntermediateDirectories: true)
        for (step, move) in journal.moves.enumerated() {
            let from = folder(id).appendingPathComponent(move.from)
            let to = folder(id).appendingPathComponent(move.to)
            if files.fileExists(atPath: from.path) {
                try Self.requireRegularFile(from)
                if files.fileExists(atPath: to.path) {
                    // Only a finished move leaves the target; two different drawings are never resolved by guessing.
                    guard try Data(contentsOf: from) == Data(contentsOf: to) else { throw LibraryError.invalidDocument }
                    try files.removeItem(at: from)
                } else {
                    try files.moveItem(at: from, to: to)
                }
            }
            try migrationFault?(step + 1)
        }
        // A crash after `pages.json` but before the journal went keeps the committed manifest as it is.
        if !files.fileExists(atPath: pageManifestURL(id).path) {
            try writePageManifest(journal.manifest, id)
        }
        try files.removeItem(at: journalURL)
    }

    private func readInk(_ id: UUID, _ pageID: String) throws -> Data? {
        let url = inkURL(id, pageID)
        guard files.fileExists(atPath: url.path) else { return nil }
        try Self.requireRegularFile(url)
        return try Data(contentsOf: url)
    }

    private func writePageManifest(_ manifest: PageManifest, _ id: UUID) throws {
        try ManifestCodec.encoder().encode(manifest).write(to: pageManifestURL(id), options: .atomic)
    }

    public func archive(documentID: UUID) throws {
        var record = try read(documentID)
        record.status = .archived
        try write(record)
        try refreshPairs()
    }

    public func unarchive(documentID: UUID) throws {
        var record = try read(documentID)
        if record.status == .archived {
            let hasCurrentCollision = try documents().contains {
                $0.id != documentID && $0.status == .current && $0.identity == record.identity
            }
            record.status = hasCurrentCollision ? .olderVersion : .current
            try write(record)
        }
        try refreshPairs()
    }

    public func relink(documentID: UUID, entry: ManifestEntry) throws {
        var record = try read(documentID)
        // No delivered copy ever takes over a grid notebook (EP188) or a PDF from a Mac import folder (EP242).
        guard !record.isOutsideDeliveries else { throw LibraryError.invalidDocument }
        guard record.source.sha256 == entry.sha256 else { throw LibraryError.hashMismatch }
        guard record.role == entry.role else { throw LibraryError.invalidDocument }
        let hasCurrentCollision = try documents().contains {
            $0.id != documentID && $0.status == .current && $0.identity == entry.identity
        }
        guard !hasCurrentCollision else { throw LibraryError.invalidDocument }
        if record.role == .student {
            let identityURL = root.appendingPathComponent(".source-identities.json")
            var identities = try sourceIdentities(at: identityURL)
            let indices = identities.indices.filter { identities[$0].source == record.source.source }
            for index in indices {
                identities[index].relinkedDocument = RelinkedSource(documentID: documentID, sha256: record.source.sha256)
            }
            // Save the receipt first: interruption can leave the old document in place, but can never
            // leave a moved document whose retained Inbox bytes recreate its old source path.
            if !indices.isEmpty { try saveSourceIdentities(identities, to: identityURL) }
        }
        record.source = entry
        record.title = entry.title
        record.status = .current
        try write(record)
        try refreshPairs()
    }

    /// The record of the last library delivery that was applied completely. A delivery reaches the iPad by the
    /// nightly Inbox copy or by sync; the receipt is shared, so the same manifest is never applied twice and an
    /// older manifest arriving by the other route never undoes a newer one.
    public struct DeliveryReceipt: Codable, Equatable, Sendable {
        public let manifestSHA256: ContentHash
        public let appliedAt: Date
        /// The applied manifest's `generatedAt`. Nil in receipts written before sync existed.
        public let manifestGeneratedAt: Date?
    }
    private var deliveryReceiptURL: URL { root.appendingPathComponent(".library-delivery.json") }

    /// The last library delivery that was applied completely, if any.
    public func appliedDelivery() throws -> DeliveryReceipt? {
        guard files.fileExists(atPath: deliveryReceiptURL.path) else { return nil }
        try Self.requireRegularFile(deliveryReceiptURL)
        return try ManifestCodec.decoder().decode(DeliveryReceipt.self, from: Data(contentsOf: deliveryReceiptURL))
    }

    /// The manifest digest of the last library delivery that was applied completely, if any.
    public func appliedDeliveryDigest() throws -> ContentHash? { try appliedDelivery()?.manifestSHA256 }

    /// Records a library delivery as completely applied, so the same delivery is not read and applied again.
    public func recordAppliedDelivery(_ digest: ContentHash, generatedAt: Date? = nil, at date: Date) throws {
        try ManifestCodec.encoder().encode(DeliveryReceipt(manifestSHA256: digest, appliedAt: date, manifestGeneratedAt: generatedAt))
            .write(to: deliveryReceiptURL, options: .atomic)
    }

    public func previousVersions() throws -> [PreviousVersion] {
        let previous = root.appendingPathComponent(".Previous", isDirectory: true)
        guard files.fileExists(atPath: previous.path) else { return [] }
        try Self.requireDirectory(previous)
        return try files.contentsOfDirectory(at: previous, includingPropertiesForKeys: nil).map { directory in
            guard let id = UUID(uuidString: directory.lastPathComponent) else { throw LibraryError.invalidDocument }
            try Self.requireDirectory(directory)
            let metadata = directory.appendingPathComponent("retention.json")
            try Self.requireRegularFile(metadata)
            let version = try ManifestCodec.decoder().decode(PreviousVersion.self, from: Data(contentsOf: metadata))
            guard version.id == id else { throw LibraryError.invalidDocument }
            return version
        }
    }

    public func prunePreviousVersions(now: Date = Date()) throws {
        for version in try previousVersions() where version.expiresAt <= now {
            try files.removeItem(at: root.appendingPathComponent(".Previous/" + version.id.uuidString))
        }
    }

    private func read(_ id: UUID) throws -> DocumentRecord {
        let directory = folder(id)
        try Self.requireDirectory(directory)
        let metadata = directory.appendingPathComponent("doc.json")
        try Self.requireRegularFile(metadata)
        let doc = try ManifestCodec.decoder().decode(DocumentRecord.self, from: Data(contentsOf: metadata))
        guard doc.id == id, doc.pageCount > 0,
              doc.inkPages.allSatisfy({ (0..<doc.pageCount).contains($0) }),
              doc.inkPages.isEmpty || doc.hasInk else { throw LibraryError.invalidDocument }
        return doc
    }

    /// Stores `DiffPlanner.pairs(in:)` on every record whose link changed. Untouched records keep their format.
    private func refreshPairs() throws {
        let documents = try documents()
        let pairs = DiffPlanner.pairs(in: documents)
        for var doc in documents where doc.pairedDocumentID != pairs[doc.id] {
            doc.pairedDocumentID = pairs[doc.id]
            try write(doc)
        }
    }

    private func refreshedPairs(_ id: UUID) throws -> DocumentRecord {
        try refreshPairs()
        return try read(id)
    }

    private func validate(_ data: Data, entry: ManifestEntry, pageCount: Int) throws {
        guard pageCount > 0, !data.isEmpty else { throw LibraryError.invalidDocument }
        guard Int64(data.count) == entry.size, ContentHash.digest(data) == entry.sha256 else { throw LibraryError.hashMismatch }
    }

    private struct SourceIdentity: Codable {
        let url: String
        var source: SourcePath
        var relinkedDocument: RelinkedSource? = nil
    }

    private struct RelinkedSource: Codable {
        let documentID: UUID
        let sha256: ContentHash
    }

    private func sourceIdentities(at url: URL) throws -> [SourceIdentity] {
        guard files.fileExists(atPath: url.path) else { return [] }
        try Self.requireRegularFile(url)
        let identities = try ManifestCodec.decoder().decode([SourceIdentity].self, from: Data(contentsOf: url))
        let keys = identities.map { $0.source.classFolder + "\u{0}" + $0.url }
        guard Set(keys).count == keys.count,
              Set(identities.map { $0.source.key }).count == identities.count else { throw LibraryError.invalidDocument }
        return identities
    }

    private func saveSourceIdentities(_ identities: [SourceIdentity], to url: URL) throws {
        try ManifestCodec.encoder().encode(identities.sorted {
            $0.source.key == $1.source.key ? $0.url < $1.url : $0.source.key < $1.source.key
        }).write(to: url, options: .atomic)
    }

    private func write(_ doc: DocumentRecord) throws {
        try Self.requireDirectory(folder(doc.id))
        try ManifestCodec.encoder().encode(doc).write(to: folder(doc.id).appendingPathComponent("doc.json"), options: .atomic)
    }

    private func create(_ doc: DocumentRecord, pdf: Data) throws {
        let stage = root.appendingPathComponent(".staging-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: stage) }
        try pdf.write(to: stage.appendingPathComponent("original.pdf"), options: .atomic)
        try ManifestCodec.encoder().encode(doc).write(to: stage.appendingPathComponent("doc.json"), options: .atomic)
        try files.moveItem(at: stage, to: folder(doc.id))
    }

    private struct Replacement: Codable {
        let documentID: UUID
        let previousID: UUID
        let stageID: UUID
    }

    /// Test hook: called at each step of a replacement, so a test can look at the library as a crash there leaves it.
    private var replacementStep: (@Sendable (Int) -> Void)?
    func setReplacementStep(_ step: (@Sendable (Int) -> Void)?) { replacementStep = step }

    private func replace(_ old: DocumentRecord, with new: DocumentRecord, pdf: Data, now: Date) throws {
        try swap(old.id, now: now) { stage in
            try files.createDirectory(at: stage, withIntermediateDirectories: false)
            try pdf.write(to: stage.appendingPathComponent("original.pdf"), options: .atomic)
            try ManifestCodec.encoder().encode(new).write(to: stage.appendingPathComponent("doc.json"), options: .atomic)
        }
    }

    /// Puts the folder `build` makes in the place of document `id`'s, which is kept aside. Wherever the app stops, the
    /// next launch has the whole old one or the whole new one.
    private func swap(_ id: UUID, now: Date, build: (URL) throws -> Void) throws {
        let journal = Replacement(documentID: id, previousID: UUID(), stageID: UUID())
        let stage = root.appendingPathComponent(".staging-" + journal.stageID.uuidString)
        let previousRoot = root.appendingPathComponent(".Previous", isDirectory: true)
        try files.createDirectory(at: previousRoot, withIntermediateDirectories: true)
        try Self.requireDirectory(previousRoot)
        let previous = previousRoot.appendingPathComponent(journal.previousID.uuidString)
        let journalURL = root.appendingPathComponent(".replacement.json")
        do { try build(stage) } catch {
            try? files.removeItem(at: stage)
            throw error
        }
        replacementStep?(0)
        try ManifestCodec.encoder().encode(journal).write(to: journalURL, options: .atomic)
        replacementStep?(1)
        do {
            let retention = PreviousVersion(id: journal.previousID, documentID: id, expiresAt: now.addingTimeInterval(DiffPlanner.previousRetention))
            // Write retention before the move; recovery never leaves an untracked old version.
            try ManifestCodec.encoder().encode(retention).write(to: folder(id).appendingPathComponent("retention.json"), options: .atomic)
            replacementStep?(2)
            try files.moveItem(at: folder(id), to: previous)
            replacementStep?(3)
            try files.moveItem(at: stage, to: folder(id))
            replacementStep?(4)
            try files.removeItem(at: journalURL)
        } catch {
            try? Self.recoverReplacement(in: root)
            throw error
        }
    }

    private static func recoverReplacement(in root: URL) throws {
        let files = FileManager.default
        let journalURL = root.appendingPathComponent(".replacement.json")
        guard files.fileExists(atPath: journalURL.path) else { return }
        try requireRegularFile(journalURL)
        let journal = try ManifestCodec.decoder().decode(Replacement.self, from: Data(contentsOf: journalURL))
        let current = root.appendingPathComponent(journal.documentID.uuidString)
        let stage = root.appendingPathComponent(".staging-" + journal.stageID.uuidString)
        let previous = root.appendingPathComponent(".Previous/" + journal.previousID.uuidString)
        if !files.fileExists(atPath: current.path) {
            if files.fileExists(atPath: stage.path) {
                try requireDirectory(stage)
                try files.moveItem(at: stage, to: current)
            } else {
                try requireDirectory(previous)
                try files.moveItem(at: previous, to: current)
            }
        }
        if files.fileExists(atPath: stage.path) { try requireDirectory(stage); try files.removeItem(at: stage) }
        try files.removeItem(at: journalURL)
    }

    private func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    private func inkFolder(_ id: UUID) -> URL { folder(id).appendingPathComponent("ink", isDirectory: true) }
    private func inkURL(_ id: UUID, _ pageID: String) -> URL { inkFolder(id).appendingPathComponent(pageID + ".drawing") }
    private func pageManifestURL(_ id: UUID) -> URL { folder(id).appendingPathComponent("pages.json") }
    private func migrationJournalURL(_ id: UUID) -> URL { folder(id).appendingPathComponent(".pages-migration.json") }
    static func requireDirectory(_ url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw LibraryError.invalidDocument }
    }
    static func requireRegularFile(_ url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw LibraryError.invalidDocument }
    }
    private static func updatedTitle(_ entry: ManifestEntry, date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_SG")
        formatter.timeZone = TimeZone(identifier: "Asia/Singapore")
        formatter.dateFormat = "d MMM"
        let stamp = " (updated " + formatter.string(from: date) + ")"
        // A version-1 title is a filename; a publication title is a display name with no extension.
        guard entry.publication == nil else { return entry.title + stamp }
        return (entry.title as NSString).deletingPathExtension + stamp + ".pdf"
    }
}
