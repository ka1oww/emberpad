import Foundation

public enum DocumentStatus: String, Codable, Sendable { case current, olderVersion, archived }

/// One document version's `doc.json`. Format 2 carries the manifest's publication record (subject, class tag,
/// paper key, role and display title) inside `source`, and a stored `pairedDocumentID`. Format 1 still loads as a
/// Student copy whose subject is its class folder, and is written back as format 2.
public struct DocumentRecord: Identifiable, Equatable, Codable, Sendable {
    public static let currentFormatVersion = 2
    /// The format this record is written in. A decoded format-1 record is upgraded in memory.
    public let formatVersion: Int
    public let id: UUID
    public var source: ManifestEntry
    public var title: String
    public let pageCount: Int
    public let importedAt: Date
    public var hasInk: Bool
    public var status: DocumentStatus
    public var isUpdated: Bool
    public var inkPages: Set<Int>
    /// The current copy of the opposite role with the same paper key, from `DiffPlanner.pairs(in:)`.
    /// Pairing comes only from the manifest's publication record, never from file names.
    public var pairedDocumentID: UUID?
    /// EP188: a grid notebook started on the iPad (A3 squared paper), which lives only there. It never reaches the
    /// Mac: the planner leaves it out of every delivery (no relink, replace, version or archive), and neither the ink
    /// backup nor the imported-PDF upload sends it. Written as `gridNotebook` only when true, so every other
    /// `doc.json` keeps the exact bytes it had.
    public let isGridNotebook: Bool

    /// EP242: a PDF from a subfolder of the Mac's Ember Slate Imports folder, filed in the library folder of that name,
    /// which may also be a subject the Mac delivers. No delivery ever touches it, even one with the same path or the
    /// same bytes: that copy is filed beside it. Its ink is backed up as any worksheet's. Written as `macFolderImport`
    /// only when true.
    public let isMacFolderImport: Bool

    /// Left out of every library delivery: never relinked, replaced, versioned or archived by one.
    var isOutsideDeliveries: Bool { isGridNotebook || isMacFolderImport }

    /// EP249: the homework instructions that have cleared this worksheet's old ink, latest last, so that none does it
    /// twice. Written only when there are some.
    public internal(set) var clearedLessons: [String] = []
    /// EP249: a new value each time old ink was taken off some pages. Ink from an editor that opened the worksheet before
    /// that is refused (`LibraryStore.saveDrawing`), so the old ink cannot come back. Written only when set.
    public internal(set) var inkClearing: UUID?

    /// Local provenance only. Legacy loose imports are recognized from their Inbox or Files receipts.
    public var isLooseImport: Bool = false
    public var canMoveToFolder: Bool { isLooseImport && paperKey == nil && !isGridNotebook && status == .current }

    /// Fixed for the lifetime of a document: a role change files a new document and never moves ink.
    public var role: DocumentRole { source.role }
    public var subject: String { source.subject }
    public var classTag: String? { source.classTag }
    public var paperKey: PaperKey? { source.paperKey }
    /// Listed only under **Archived**: archived on this iPad, or delivered with the manifest's archived mark.
    public var showsAsArchived: Bool { status == .archived || source.isArchived }
    /// Never equal to a delivered copy's when the notebook is outside deliveries, so none can land on it.
    var identity: DocumentIdentity {
        DocumentIdentity(source: source.source, role: role, isOutsideDeliveries: isOutsideDeliveries)
    }

    public init(id: UUID = UUID(), source: ManifestEntry, pageCount: Int, importedAt: Date,
                hasInk: Bool = false, status: DocumentStatus = .current, title: String? = nil, isUpdated: Bool = false,
                pairedDocumentID: UUID? = nil, isGridNotebook: Bool = false, isMacFolderImport: Bool = false) {
        self.id = id
        self.formatVersion = Self.currentFormatVersion
        self.source = source
        self.title = title ?? source.title
        self.pageCount = pageCount
        self.importedAt = importedAt
        self.hasInk = hasInk
        self.status = status
        self.isUpdated = isUpdated
        self.inkPages = []
        self.pairedDocumentID = pairedDocumentID
        self.isGridNotebook = isGridNotebook
        self.isMacFolderImport = isMacFolderImport
    }

    enum CodingKeys: String, CodingKey {
        case formatVersion, id, source, title, pageCount, importedAt, hasInk, status, isUpdated, inkPages, pairedDocumentID
        case isLooseImport, clearedLessons, inkClearing
        case isGridNotebook = "gridNotebook"
        case isMacFolderImport = "macFolderImport"
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let format = try c.decode(Int.self, forKey: .formatVersion)
        let source = try c.decode(ManifestEntry.self, forKey: .source)
        // Format 1 predates publication records, so it cannot carry a role.
        guard (1...Self.currentFormatVersion).contains(format), format > 1 || source.publication == nil
        else { throw LibraryError.invalidDocument }
        formatVersion = Self.currentFormatVersion
        id = try c.decode(UUID.self, forKey: .id)
        self.source = source
        title = try c.decode(String.self, forKey: .title)
        pageCount = try c.decode(Int.self, forKey: .pageCount)
        importedAt = try c.decode(Date.self, forKey: .importedAt)
        hasInk = try c.decode(Bool.self, forKey: .hasInk)
        status = try c.decode(DocumentStatus.self, forKey: .status)
        isUpdated = try c.decode(Bool.self, forKey: .isUpdated)
        inkPages = try c.decode(Set<Int>.self, forKey: .inkPages)
        pairedDocumentID = try c.decodeIfPresent(UUID.self, forKey: .pairedDocumentID)
        isGridNotebook = try c.decodeIfPresent(Bool.self, forKey: .isGridNotebook) ?? false
        isMacFolderImport = try c.decodeIfPresent(Bool.self, forKey: .isMacFolderImport) ?? false
        isLooseImport = try c.decodeIfPresent(Bool.self, forKey: .isLooseImport) ?? false
        clearedLessons = try c.decodeIfPresent([String].self, forKey: .clearedLessons) ?? []
        inkClearing = try c.decodeIfPresent(UUID.self, forKey: .inkClearing)
        // Neither comes from a library delivery, so neither carries a publication record.
        guard !(isGridNotebook || isMacFolderImport) || source.publication == nil else { throw LibraryError.invalidDocument }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(formatVersion, forKey: .formatVersion)
        try c.encode(id, forKey: .id)
        try c.encode(source, forKey: .source)
        try c.encode(title, forKey: .title)
        try c.encode(pageCount, forKey: .pageCount)
        try c.encode(importedAt, forKey: .importedAt)
        try c.encode(hasInk, forKey: .hasInk)
        try c.encode(status, forKey: .status)
        try c.encode(isUpdated, forKey: .isUpdated)
        try c.encode(inkPages, forKey: .inkPages)
        try c.encodeIfPresent(pairedDocumentID, forKey: .pairedDocumentID)
        if isGridNotebook { try c.encode(true, forKey: .isGridNotebook) }
        if isMacFolderImport { try c.encode(true, forKey: .isMacFolderImport) }
        if isLooseImport { try c.encode(true, forKey: .isLooseImport) }
        if !clearedLessons.isEmpty { try c.encode(clearedLessons, forKey: .clearedLessons) }
        try c.encodeIfPresent(inkClearing, forKey: .inkClearing)
    }
}

public enum SyncAction: Equatable, Sendable {
    case unchanged(documentID: UUID)
    case importNew(ManifestEntry)
    case replace(documentID: UUID, entry: ManifestEntry, retainPreviousUntil: Date)
    /// New bytes for a delivered copy with ink (EP245): it is replaced in place like any other, but only once the Mac
    /// has confirmed a backup of that ink.
    case replaceAfterBackup(documentID: UUID, entry: ManifestEntry, retainPreviousUntil: Date)
    /// New bytes at the path of an inked worksheet that no delivery brought: they are filed beside it.
    case addVersion(olderDocumentID: UUID, entry: ManifestEntry)
    case archive(documentID: UUID)
    /// No download: the same bytes take a new path or updated publication metadata.
    case relink(documentID: UUID, entry: ManifestEntry)
}

/// Plans a complete manifest. Incremental Inbox deliveries must not call this with a partial manifest.
///
/// A document's identity is its source path plus role, and its role never changes. Rules, in order:
/// 1. Same path and role: same bytes are unchanged (or relinked when only publication metadata changed);
///    new bytes replace the copy in place, and one with ink only after the Mac has confirmed a backup of it (EP245), a
///    Teacher copy's too. An inked worksheet that no delivery brought is never replaced: the new bytes go beside it.
/// 2. A Teacher copy at a new path follows its paper key to the one uninked Teacher document with that key, relinked
///    when the bytes match and replaced in place otherwise.
/// 3. Otherwise identical bytes of the same role relink when unambiguous (Student rename or class move), a current
///    copy before an archived one.
/// 4. Otherwise the entry imports new, and current documents left unmatched are archived, never deleted.
/// No rule replaces an inked document without that backup, moves ink to other bytes, or changes a document's role.
/// Grid notebooks (EP188) and PDFs from the Mac's import folders (EP242) are left out of the plan altogether: no action
/// ever names one.
public enum DiffPlanner {
    public static let previousRetention: TimeInterval = 30 * 86_400

    public static func plan(remote: Manifest, local all: [DocumentRecord], now: Date) throws -> [SyncAction] {
        let local = all.filter { !$0.isOutsideDeliveries }
        let candidates = local.filter { $0.status != .olderVersion }
        let current = candidates.filter { $0.status == .current }
        guard Set(local.map(\.id)).count == local.count,
              Set(current.map(\.identity)).count == current.count else { throw LibraryError.invalidDocument }
        let remoteIdentities = Set(remote.files.map(\.identity))
        let exact = Dictionary(uniqueKeysWithValues: current.map { ($0.identity, $0) })
        let retainUntil = now.addingTimeInterval(previousRetention)
        var used = Set<UUID>()
        var resolved: [SourcePath: SyncAction] = [:]
        func available(_ doc: DocumentRecord, for entry: ManifestEntry) -> Bool {
            !used.contains(doc.id) && doc.role == entry.role &&
            (!remoteIdentities.contains(doc.identity) || doc.status == .archived)
        }

        // Reserve exact paths first so a duplicate at a new path cannot take another PDF's ink.
        for entry in remote.files {
            guard let doc = exact[entry.identity] else { continue }
            used.insert(doc.id)
            resolved[entry.source] = action(at: doc, for: entry, retainPreviousUntil: retainUntil)
        }

        for entry in remote.files where resolved[entry.source] == nil && entry.role == .teacher {
            let keyed = candidates.filter { available($0, for: entry) && $0.paperKey == entry.paperKey && !$0.hasInk }
            let currentKeyed = keyed.filter { $0.status == .current }
            let pool = currentKeyed.isEmpty ? keyed : currentKeyed
            guard pool.count == 1, let doc = pool.first else { continue }
            used.insert(doc.id)
            resolved[entry.source] = doc.source.sha256 == entry.sha256 ? .relink(documentID: doc.id, entry: entry)
                : .replace(documentID: doc.id, entry: entry, retainPreviousUntil: retainUntil)
        }

        let unmatched = remote.files.filter { resolved[$0.source] == nil }
        for entry in unmatched {
            let identical = candidates.filter { available($0, for: entry) && $0.source.sha256 == entry.sha256 }
            let inUse = identical.filter { $0.status == .current }
            let matching = inUse.isEmpty ? identical : inUse
            let remoteMatches = unmatched.filter { $0.sha256 == entry.sha256 && $0.role == entry.role }.count
            if matching.count == 1, remoteMatches == 1, let doc = matching.first {
                used.insert(doc.id)
                resolved[entry.source] = .relink(documentID: doc.id, entry: entry)
            } else {
                resolved[entry.source] = .importNew(entry)
            }
        }
        return remote.files.compactMap { resolved[$0.source] } +
            current.filter { !used.contains($0.id) }.sorted { $0.id.uuidString < $1.id.uuidString }.map { .archive(documentID: $0.id) }
    }

    /// Rule 1, shared with incremental imports: `doc` is the current document with `entry`'s path and role.
    static func action(at doc: DocumentRecord, for entry: ManifestEntry, retainPreviousUntil: Date) -> SyncAction {
        if doc.source.sha256 == entry.sha256 {
            return doc.source.publication == entry.publication ? .unchanged(documentID: doc.id) : .relink(documentID: doc.id, entry: entry)
        }
        guard doc.hasInk else { return .replace(documentID: doc.id, entry: entry, retainPreviousUntil: retainPreviousUntil) }
        return doc.paperKey == nil ? .addVersion(olderDocumentID: doc.id, entry: entry)
            : .replaceAfterBackup(documentID: doc.id, entry: entry, retainPreviousUntil: retainPreviousUntil)
    }

    /// Links each document with a paper key to the single current document of the opposite role sharing that key.
    /// Ambiguous or missing counterparts link to nothing.
    public static func pairs(in documents: [DocumentRecord]) -> [UUID: UUID] {
        var currentCopies: [PaperKey: [DocumentRole: [UUID]]] = [:]
        for doc in documents where doc.status == .current {
            guard let key = doc.paperKey else { continue }
            currentCopies[key, default: [:]][doc.role, default: []].append(doc.id)
        }
        var result: [UUID: UUID] = [:]
        for doc in documents {
            guard let key = doc.paperKey, let counterparts = currentCopies[key]?[doc.role.counterpart],
                  counterparts.count == 1, let paired = counterparts.first else { continue }
            result[doc.id] = paired
        }
        return result
    }
}
