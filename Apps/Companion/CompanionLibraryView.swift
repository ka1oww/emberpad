import EmberSyncKit
import SwiftUI

// TODO(EP-06): the iPad theme tokens live in the EmberPad target, which the Companion
// cannot see, so this window deliberately uses macOS system colours plus the Ember red
// badge and primary button, exactly as design 5.7 specifies. Adopt a shared token set
// here if one ever moves somewhere both targets can import. Do not create a second set.

/// What the window says about the automatic Prepare (the Companion prepares by itself when the EMBER folder changes).
struct CompanionAutoPrepareStatus: Equatable {
    /// False when FSEvents refused to watch the folder; the button is then the only way to prepare.
    var isWatching = false
    /// A change was noticed and the Prepare waits until EMBER has been quiet for a while.
    var isPending = false
    var lastPreparedAt: Date?
    var failureAt: Date?
    var failureReason: String?

    func line(time: (Date) -> String) -> String {
        guard isWatching else { return "Not watching the EMBER folder. Click Prepare iPad library after a change." }
        if isPending { return "Change noticed in EMBER · prepares once the changes settle" }
        if let lastPreparedAt { return "Prepared automatically \(time(lastPreparedAt)) · watching EMBER for changes" }
        return "Watching EMBER for changes · prepares automatically"
    }

    func failureLine(time: (Date) -> String) -> String? {
        guard let failureAt, let failureReason else { return nil }
        return "Automatic prepare failed \(time(failureAt)): \(failureReason)"
    }
}

/// The Settings window's content (EP139; the menu-bar window's setup sections from design 5.7 before that): the Drive
/// EMBER source folder and the Prepare button, subjects with document counts, the list of PDFs not read this time, the
/// iPad pairing and sync section with the ink backup folder and Open at login, and the renewal line. Values in, actions
/// out, so the window can render a synthetic snapshot (screenshots, tests) as well as the live models without touching
/// the real library.
struct CompanionSettingsContent: View {
    static let emberRed = Color(red: 178 / 255, green: 58 / 255, blue: 46 / 255)

    /// Nil when no folder was chosen and the Drive EMBER folder was not found.
    let folder: URL?
    let isSourceAvailable: Bool
    let isPreparing: Bool
    let snapshot: LibrarySnapshot?
    let scannedAt: Date?
    let message: String?
    var autoStatus = CompanionAutoPrepareStatus()
    let onChooseFolder: () -> Void
    let onPrepare: () -> Void
    var pairing: CompanionPairingStatus = .notPaired
    var pairingMessage: String?
    var onPair: () -> Void = {}
    var onForgetPairing: () -> Void = {}
    var lastSyncedAt: Date?
    /// EP-33: where the iPad's ink backup is kept, when it last arrived, and why a chosen folder was refused.
    var backupFolder: URL?
    var lastBackupAt: Date?
    var backupMessage: String?
    var onChooseBackupFolder: () -> Void = {}
    var onShowBackupFolder: () -> Void = {}
    /// EP165: the Ember Slate Imports folder, PDFs imported on the iPad and PDFs to send to it.
    var importsFolder: URL?
    var onShowImportsFolder: () -> Void = {}
    var loginItem: CompanionLoginItemState = .off
    var loginItemMessage: String?
    var onSetOpenAtLogin: (Bool) -> Void = { _ in }
    var onOpenLoginItems: () -> Void = {}

    /// Document counts per subject: the fixed Drive EMBER subjects first, then any other subject found.
    static func subjectCounts(_ snapshot: LibrarySnapshot?) -> [(subject: String, documents: Int)] {
        let counts = snapshot?.documentCounts ?? [:]
        return EmberLibrarySource.displayOrder(counts.keys).map { ($0, counts[$0, default: 0]) }
    }

    static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    /// The window's sections, top to bottom, with a divider between each.
    enum Section: String, CaseIterable {
        case emberFolder, subjects, notRead, iPadPairing, inkBackup, openAtLogin, renewal, installedBuild
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Section.allCases, id: \.self) { section in
                if section != Section.allCases.first { Divider() }
                view(for: section)
            }
        }
    }

    @ViewBuilder private func view(for section: Section) -> some View {
        switch section {
        case .emberFolder: sourceSection
        case .subjects: subjectsSection
        case .notRead: notFoundSection
        case .iPadPairing: iPadSection
        case .inkBackup: backupRow
        case .openAtLogin: openAtLoginRow
        case .renewal: renewalSection
        case .installedBuild: installedBuildRow
        }
    }

    // MARK: 1. Source folder

    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "folder")
                VStack(alignment: .leading, spacing: 1) {
                    Text(folder?.lastPathComponent ?? "Drive EMBER folder").font(.system(size: 13, weight: .semibold))
                    Text(folder?.path ?? "Google Drive › My Drive › EMBER").font(.system(size: 11)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            if !isSourceAvailable {
                Label("EMBER folder not found", systemImage: "exclamationmark.triangle")
                    .font(.system(size: 12)).foregroundStyle(.red)
            }
            HStack {
                Button("Choose EMBER folder…", action: onChooseFolder)
                    .buttonStyle(.bordered)
                    .disabled(isPreparing)
                Button(isPreparing ? "Preparing…" : "Prepare iPad library", action: onPrepare)
                    .buttonStyle(.borderedProminent)
                    .tint(Self.emberRed)
                    .disabled(!isSourceAvailable || isPreparing)
            }
            if isPreparing {
                ProgressView().scaleEffect(0.8)
            }
            if folder != nil, isSourceAvailable {
                autoPrepareLine
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    /// The automatic Prepare: what it is doing, when it last ran, and why it last failed. Never a popup.
    private var autoPrepareLine: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(autoStatus.line(time: Self.timeFormatter.string(from:)))
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let failure = autoStatus.failureLine(time: Self.timeFormatter.string(from:)) {
                Text(failure).font(.system(size: 11)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: 2. Subjects with counts

    private var subjectsSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Self.subjectCounts(snapshot), id: \.subject) { row in
                HStack {
                    Text(row.subject).font(.system(size: 13))
                    Spacer()
                    Text(snapshot == nil ? "—" : "\(row.documents)").font(.system(size: 13))
                        .foregroundStyle(row.documents > 0 ? .primary : .secondary)
                }
            }
            Text(subjectsFooter).font(.system(size: 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
            if let message {
                Text(message).font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    private var subjectsFooter: String {
        guard let snapshot, let scannedAt else {
            return isPreparing ? "Reading the EMBER folder…" : "Not prepared yet."
        }
        return "\(snapshot.documents.count) documents · \(snapshot.pairCount) pairs · " +
            "\(snapshot.singleCopyCount) single · \(snapshot.archivedCount) archived\n" +
            "scanned \(Self.timeFormatter.string(from: scannedAt))"
    }

    // MARK: Not-read list (stays on the Mac)

    private var notFoundSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Not read this time").font(.system(size: 13, weight: .semibold))
            if let snapshot {
                Text(readSummary(snapshot)).font(.system(size: 12))
                    .foregroundStyle(.secondary)
                if !snapshot.misses.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(snapshot.misses.enumerated()), id: \.offset) { _, miss in
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Image(systemName: "exclamationmark.triangle").font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                    Text(miss.path).font(.system(size: 12))
                                        .lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Text(miss.reason.rawValue).font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 120)
                }
            } else if !isPreparing {
                Text("Prepare the library to see any PDF that could not be read.").font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    private func readSummary(_ snapshot: LibrarySnapshot) -> String {
        let read = snapshot.documents.count.formatted(IntegerFormatStyle<Int>.number.grouping(.automatic))
        let skipped = snapshot.skippedLeftoverPDFs.formatted(IntegerFormatStyle<Int>.number.grouping(.automatic))
        if snapshot.misses.isEmpty {
            return "All \(read) documents read · \(skipped) build files skipped"
        }
        let notRead = snapshot.misses.count.formatted(IntegerFormatStyle<Int>.number.grouping(.automatic))
        return "\(read) documents read · \(skipped) build files skipped · \(notRead) not read"
    }

    // MARK: 3. iPad (pairing and the sync server), the ink backup folder and open at login

    private static let pairedFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM, HH:mm"
        return formatter
    }()

    private var iPadSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("iPad").font(.system(size: 13, weight: .semibold))
                phaseTag("PHASE 2")
            }
            switch pairing {
            case .notPaired:
                HStack(spacing: 6) {
                    Circle().fill(.secondary).frame(width: 8, height: 8)
                    Text("Not paired. Pair the iPad to sync over Wi-Fi or directly.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Button("Pair iPad…", action: onPair).buttonStyle(.bordered)
            case .paired(let createdAt, let shortID):
                HStack(spacing: 6) {
                    Circle().fill(.green).frame(width: 8, height: 8)
                    Text(pairedLine(createdAt: createdAt, shortID: shortID))
                        .font(.system(size: 12))
                }
                HStack {
                    Button("Show pairing code…", action: onPair).buttonStyle(.bordered)
                    Button("Forget iPad", role: .destructive, action: onForgetPairing).buttonStyle(.bordered)
                }
            }
            if let pairingMessage {
                Text(pairingMessage).font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    private func pairedLine(createdAt: Date, shortID: String) -> String {
        let synced = lastSyncedAt.map { "synced \(Self.timeFormatter.string(from: $0))" } ?? "not synced yet"
        return "Paired (\(shortID)) · \(Self.pairedFormatter.string(from: createdAt)) · \(synced)"
    }

    /// The ink backup folder (EP-33): one way, iPad to Mac, kept here by subject and paper.
    private var backupRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "externaldrive").font(.system(size: 11))
                VStack(alignment: .leading, spacing: 1) {
                    Text("Ink backup").font(.system(size: 12, weight: .semibold))
                    Text(backupFolder.map { $0.path.replacingOccurrences(of: NSHomeDirectory(), with: "~") } ?? "Not set")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            Text(lastBackupAt.map { "Last backup \(Self.pairedFormatter.string(from: $0))" } ?? "No ink backed up this session yet.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            HStack {
                Button("Choose backup folder…", action: onChooseBackupFolder).buttonStyle(.bordered).controlSize(.small)
                Button("Show in Finder", action: onShowBackupFolder).buttonStyle(.link).font(.system(size: 11))
            }
            if let backupMessage {
                Text(backupMessage).font(.system(size: 11)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let importsFolder {
                HStack(spacing: 6) {
                    Image(systemName: "tray.and.arrow.down").font(.system(size: 11))
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Imported PDFs").font(.system(size: 12, weight: .semibold))
                        Text(importsFolder.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                .padding(.top, 4)
                Text("PDFs imported on the iPad are copied here. Drop a PDF here to send it to the iPad.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Show in Finder", action: onShowImportsFolder).buttonStyle(.link).font(.system(size: 11))
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    /// Off until the user turns it on; the Companion never registers itself.
    private var openAtLoginRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Open at login", isOn: Binding(get: { loginItem == .on || loginItem == .needsApproval },
                                                  set: { onSetOpenAtLogin($0) }))
                .toggleStyle(.switch).controlSize(.mini).font(.system(size: 12))
                .disabled(loginItem == .unavailable)
            switch loginItem {
            case .needsApproval:
                Button("Allow in Login Items…", action: onOpenLoginItems).buttonStyle(.link).font(.system(size: 11))
            case .unavailable:
                Text("Move Ember Companion to Applications to open it at login.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            case .on, .off:
                EmptyView()
            }
            if let loginItemMessage {
                Text(loginItemMessage).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    // MARK: 4. Renewal (static placeholder; nothing is loaded, installed or scheduled)

    private var renewalSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Install renewal").font(.system(size: 13, weight: .semibold))
                phaseTag("LATER")
            }
            Text("Not installed · nothing scheduled.")
                .font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    // MARK: Installed build

    private var installedBuildRow: some View {
        Text(InstalledBuild(info: Bundle.main.infoDictionary ?? [:]).line)
            .font(.system(size: 11)).foregroundStyle(.secondary)
            .textSelection(.enabled)
            .padding(.horizontal, 14).padding(.vertical, 8)
    }

    private func phaseTag(_ text: String) -> some View {
        Text(text).font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(.quaternary, in: Capsule())
            .foregroundStyle(.secondary)
    }
}
