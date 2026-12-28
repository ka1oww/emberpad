import Foundation

// EP245: back up a worksheet's ink, hear from the Mac that it holds that very ink, and only then let something clear or
// move it. A new delivery of a worksheet with ink, and an older version left beside a current one, both go through here.

/// Everything of one worksheet that an update would take away, read in one step, so no stroke can fall between two reads.
public struct InkSnapshot: Sendable {
    public let record: DocumentRecord
    public let manifest: PageManifest
    /// The saved ink, by page index in reading order.
    public let drawings: [Int: Data]
    /// The encoded `InkPackage`: the same ink and pages always give the same bytes.
    public let package: Data
    public let hash: ContentHash

    init(record: DocumentRecord, manifest: PageManifest, drawings: [Int: Data]) throws {
        self.record = record
        self.manifest = manifest
        self.drawings = drawings
        package = try InkPackage(record: record, manifest: manifest, drawings: drawings).encoded()
        hash = .digest(package)
    }

    /// Ink on a page, or pages the teacher added, moved or turned.
    public var holdsWork: Bool { !drawings.isEmpty || manifest.hasCustomLayout }
}

/// Proof that nothing of worksheet `documentID` would be lost by clearing it: the Mac said in this sync that it holds
/// the ink package with SHA-256 `inkHash`, or the worksheet held no ink and no added pages. Only `ConfirmedInkQueue`
/// makes one. The library compares it with the ink it holds at the moment of the change, so ink written since is safe.
public struct ConfirmedInk: Equatable, Sendable {
    public let documentID: UUID
    public let inkHash: ContentHash

    init(documentID: UUID, inkHash: ContentHash) {
        self.documentID = documentID
        self.inkHash = inkHash
    }
}

/// One worksheet whose ink must be on the Mac before `clear` may run.
public struct InkClearRequest: Sendable {
    public let documentID: UUID
    /// Makes the change, giving the proof to the library. Throwing `LibraryError.inkChangedSinceBackup` starts again
    /// with the ink as it is now; any other error leaves the worksheet for the next sync.
    public let clear: @Sendable (ConfirmedInk) async throws -> Void

    public init(documentID: UUID, clear: @escaping @Sendable (ConfirmedInk) async throws -> Void) {
        self.documentID = documentID
        self.clear = clear
    }
}

/// The part of a sync's backup that lets worksheets be cleared, one at a time. Each one's ink package is always offered
/// to the Mac again, whatever the ledger says, so the answer is about the Mac as it is now; its flattened PDF is offered
/// when the Mac has not confirmed one of this ink. `clear` runs only when every offer was confirmed. Without a
/// connection, or with a Companion too old to take a backup, nothing is ever cleared.
public actor ConfirmedInkQueue: InkBackupSource {
    /// How often one worksheet is backed up again in one sync because it was written on meanwhile.
    static let attempts = 3

    private struct Active {
        let request: InkClearRequest
        let attempt: Int
        let inkHash: ContentHash
        var toSend: [InkBackupUpload]
        /// Offered to the Mac, not confirmed yet.
        var offered: ContentHash?
    }

    private let store: LibraryStore
    private let backup: InkBackupQueue
    private var requests: [(request: InkClearRequest, attempt: Int)]
    private var active: Active?
    /// Worksheets whose change was made.
    public private(set) var cleared: [UUID] = []
    /// Worksheets left as they are for the next sync, with why.
    public private(set) var waiting: [UUID: String] = [:]

    public init(store: LibraryStore, backup: InkBackupQueue, requests: [InkClearRequest]) {
        self.store = store
        self.backup = backup
        self.requests = requests.map { ($0, 1) }
    }

    public func next() async -> InkBackupUpload? {
        while true {
            guard var current = active else {
                guard !requests.isEmpty else { return nil }
                let (request, attempt) = requests.removeFirst()
                active = await start(request, attempt: attempt)
                continue
            }
            guard current.offered == nil else {
                // Asked for the next one without a confirmation: the Mac did not take that copy.
                waiting[current.request.documentID] = "The Mac did not confirm its ink backup."
                active = nil
                continue
            }
            if !current.toSend.isEmpty {
                let upload = current.toSend.removeFirst()
                current.offered = upload.hash
                active = current
                return upload
            }
            active = nil
            await clear(current)
        }
    }

    public func confirmed(_ upload: InkBackupUpload) async {
        await backup.confirmed(upload)
        if active?.offered == upload.hash { active?.offered = nil }
    }

    private func start(_ request: InkClearRequest, attempt: Int) async -> Active? {
        do {
            let snapshot = try await store.inkSnapshot(documentID: request.documentID)
            var uploads: [InkBackupUpload] = []
            if snapshot.holdsWork {
                let made = await backup.uploads(of: snapshot, always: [.ink])
                guard made.isComplete else {
                    waiting[request.documentID] = "Its annotated copy could not be made."
                    return nil
                }
                uploads = made.uploads
            }
            return Active(request: request, attempt: attempt, inkHash: snapshot.hash, toSend: uploads)
        } catch {
            waiting[request.documentID] = error.localizedDescription
            return nil
        }
    }

    private func clear(_ done: Active) async {
        let id = done.request.documentID
        do {
            try await done.request.clear(ConfirmedInk(documentID: id, inkHash: done.inkHash))
            cleared.append(id)
            waiting[id] = nil
        } catch LibraryError.inkChangedSinceBackup where done.attempt < Self.attempts {
            requests.insert((done.request, done.attempt + 1), at: 0)
        } catch {
            waiting[id] = error.localizedDescription
        }
    }
}
