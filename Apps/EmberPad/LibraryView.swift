import Observation
import SwiftUI
import UniformTypeIdentifiers
import EmberSyncKit

/// Library: subjects in the sidebar, and a folder browser of papers (EP-10, EP69).
///
/// Adapted from design 5.1 to the Ember main folder: the sidebar groups by
/// **subject** (publication subject, or the class folder for loose deliveries),
/// with counts over non-archived Student copies. The detail column mirrors the
/// Drive EMBER folders below the subject, GoodNotes style: folders first, then
/// worksheets, with a back control and a breadcrumb. A Teacher copy is never its own card: the
/// grid shows Student copies only, thumbnails render the Student copy's first
/// page, and the Teacher badge opens from its Student worksheet (EP-13 owns
/// that card). Every colour routes through the EP-06 `Theme` tokens.
struct LibraryView: View {
    @ObservedObject var library: LibraryController
    @ObservedObject var presentation: PresentationState
    @ObservedObject var pairing: PairingController
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var thumbnails: ThumbnailCache
    private let signingExpiryDate: Date?
    @ObservedObject var sync: SyncClient
    @State private var showImport = false
    #if DEBUG
    /// UI tests only: how many times the fileImporter completion has run.
    @State private var pickerCallbacks = 0
    #endif
    @State private var showPairing = false
    @State private var confirmForget = false
    /// EP145: the Photos picker for the projector backdrop.
    @State private var showBackdropPicker = false
    /// The open worksheet and the column visibility around it, with the document transition (EP87).
    @State private var navigator: WorksheetNavigator
    @State private var checkedLastWorksheet = false
    private let lastWorksheet: LastWorksheet

    init(library: LibraryController, presentation: PresentationState, pairing: PairingController,
         sync: SyncClient) {
        self.init(library: library, presentation: presentation, pairing: pairing, sync: sync,
                  signingExpiryDate: Self.embeddedSigningExpiryDate)
    }

    init(library: LibraryController, presentation: PresentationState, pairing: PairingController,
         sync: SyncClient, signingExpiryDate: Date?) {
        self.init(library: library, presentation: presentation, pairing: pairing, sync: sync,
                  signingExpiryDate: signingExpiryDate, thumbnailCache: nil)
    }

    init(library: LibraryController, presentation: PresentationState, pairing: PairingController,
         sync: SyncClient, signingExpiryDate: Date?, thumbnailCache: ThumbnailCache?,
         lastWorksheet: LastWorksheet = LastWorksheet(), navigator: WorksheetNavigator? = nil) {
        self.library = library
        // The open tabs are kept beside the worksheet left open, in the same defaults (EP119).
        _navigator = State(initialValue: navigator ?? WorksheetNavigator(tabStore: NotebookTabStore(defaults: lastWorksheet.defaults)))
        self.lastWorksheet = lastWorksheet
        self.sync = sync
        self.presentation = presentation
        self.pairing = pairing
        _thumbnails = StateObject(wrappedValue: thumbnailCache ?? ThumbnailCache(store: library.store))
        self.signingExpiryDate = signingExpiryDate
    }

    private static var embeddedSigningExpiryDate: Date? {
        Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
            .flatMap { try? Data(contentsOf: $0) }.flatMap { ProvisioningProfile.expirationDate(in: $0) }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $navigator.columns.visibility) {
            sidebar
        } detail: {
            NavigationStack {
                detail
                    .navigationDestination(item: $navigator.openWorksheet) { id in
                        // EP119: a tab switch swaps the editor for the other notebook's, in place.
                        EditorScreen(documentID: id, library: library, presentation: presentation,
                                     tabs: editorTabs,
                                     toggleSidebar: { navigator.columns.toggleSidebar() },
                                     animatesEntrance: navigator.openedFromCard,
                                     onClose: { pageFrame in navigator.close(pageFrame: pageFrame, reduceMotion: reduceMotion) })
                            .id(id)
                            .onAppear {
                                navigator.columns.worksheetOpened()
                                navigator.editorSwitched()
                            }
                            .onDisappear {
                                navigator.columns.worksheetClosed()
                                navigator.editorSwitched()
                            }
                    }
            }
        }
        .modifier(WorksheetFocusStatusBar())
        .background(DocumentTransitionWindowReader(cover: navigator.cover))
        .tint(Theme.tint)
        // EP129: the Mac's lesson recording, and EP152's Frozen badge, over every screen.
        .modifier(PresentLessonChrome(present: presentation.present, presentation: presentation))
        // EP177: when a lesson ends, whether to clear the ink of the worksheet it used.
        .modifier(LessonInkClearAlert(prompt: presentation.lessonInk))
        .onAppear { presentation.lessonInk.clearStored = { [library] id in await library.clearInk(id) } }
        // EP165: Import PDF opens the Files picker straight away, PDFs only, several at once, like GoodNotes'
        // Import; each PDF becomes a notebook in the folder being viewed.
        .fileImporter(isPresented: $showImport, allowedContentTypes: [.pdf], allowsMultipleSelection: true) { result in
            #if DEBUG
            pickerCallbacks += 1
            #endif
            switch result {
            case .success(let urls): Task { await library.importPDFs(urls) }
            case .failure(let error): library.showError(error.localizedDescription)
            }
        }
        #if DEBUG
        .overlay(alignment: .topLeading) {
            if UITestLaunch.showsPickerCallbacks {
                Text("\(pickerCallbacks)").font(.system(size: 1)).opacity(0.01).frame(width: 1, height: 1)
                    .accessibilityIdentifier("UITestPickerCallbacks")
            }
            if let ink = UITestLaunch.inkAfterKill {
                Text(ink).font(.system(size: 1)).opacity(0.01).frame(width: 1, height: 1)
                    .accessibilityIdentifier("UITestInkAfterKill")
            }
        }
        #endif
        .sheet(isPresented: $showPairing) { PairingScannerSheet(pairing: pairing, presentation: presentation) }
        .modifier(StudentBackdropPicker(backdrop: presentation.backdrop, isPresented: $showBackdropPicker))
        .confirmationDialog("Forget this Mac?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget Mac", role: .destructive) { pairing.forget() }
        } message: {
            Text("The pairing secret is deleted from this iPad. Also choose Forget iPad in Ember Companion, then pair again with a new code.")
        }
        .task {
            await library.refresh()
            navigator.keepTabs(library.documents)
            reopenLastWorksheet()
        }
        // EP119: a tab whose notebook was archived, replaced by a new version or removed goes from the bar.
        .onChange(of: library.documents) { _, documents in navigator.keepTabs(documents) }
        .onAppear { navigator.columns.sizeClassChanged(to: horizontalSizeClass) }
        .onChange(of: horizontalSizeClass) { _, sizeClass in navigator.columns.sizeClassChanged(to: sizeClass) }
    }

    /// Opens the Files picker. UI tests launched with the import hook hand the synthetic PDF over instead.
    private func startImport() {
        #if DEBUG
        if let url = UITestLaunch.importHookURL {
            Task { await library.importPDFs([url]) }
            return
        }
        #endif
        showImport = true
    }

    /// EP188: New › Grid Notebook. The notebook opens straight onto its first page, and Grid Notebooks is the folder
    /// the library shows when it closes.
    private func startGridNotebook() {
        Task {
            guard let id = await library.newGridNotebook() else { return }
            library.sidebarSelection = .subject(GridNotebook.subject)
            navigator.openFromCard(id, reduceMotion: reduceMotion)
        }
    }

    /// EP195: New › Recording Pages, the worksheet for the talk-over videos. It opens straight onto its first page, and
    /// Recording Pages is the folder the library shows when it closes.
    private func startRecordingPages() {
        Task {
            guard let id = await library.newRecordingPages() else { return }
            library.sidebarSelection = .subject(RecordingPages.subject)
            navigator.openFromCard(id, reduceMotion: reduceMotion)
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        let rows = library.subjectsWithCounts
        let archivedCount = library.archivedCount
        let totalCount = rows.reduce(0) { $0 + $1.count }
        return List(selection: sidebarSelectionBinding) {
            EmberAppMark()
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            Section {
                NavigationLink(value: LibrarySidebarSelection.allSubjects) {
                    SidebarSelectRow(title: "All subjects", systemImage: "square.grid.2x2",
                                     count: totalCount, selected: library.sidebarSelection == .allSubjects)
                }
                .listRowBackground(Color.clear)
                if rows.isEmpty {
                    Text("No subjects yet")
                        .font(Theme.meta)
                        .foregroundStyle(Theme.text3)
                } else {
                    ForEach(rows.map(\.name), id: \.self) { name in
                        NavigationLink(value: LibrarySidebarSelection.subject(name)) {
                            SidebarSelectRow(title: name, systemImage: "folder",
                                             count: rows.first(where: { $0.name == name })?.count ?? 0,
                                             selected: library.sidebarSelection == .subject(name))
                        }
                        .listRowBackground(Color.clear)
                    }
                }
            } header: {
                Theme.sidebarSectionHeader("Subjects")
            }
            Section {
                NavigationLink(value: LibrarySidebarSelection.archived) {
                    SidebarSelectRow(title: "Archived", systemImage: "archivebox",
                                     count: archivedCount, selected: library.sidebarSelection == .archived)
                }
                .listRowBackground(Color.clear)
            } header: {
                Theme.sidebarSectionHeader("Library")
            }
#if DEBUG
            // EP-03 probe entry. Compiled out of Release; release behaviour unchanged.
            Section("Debug") {
                NavigationLink("Device checks") { DeviceChecksView(presentation: presentation) }
            }
#endif
        }
        .listStyle(.sidebar)
        // The sidebar is `surface2` (design 5.1), the same as its footer, so the two read as one column.
        .scrollContentBackground(.hidden)
        .background(Theme.surface2)
        .buttonStyle(.plain)
        .navigationSplitViewColumnWidth(min: 300, ideal: 300, max: 300)
        .navigationTitle("")
        .safeAreaInset(edge: .bottom) { sidebarFooter }
    }

    private var sidebarSelectionBinding: Binding<LibrarySidebarSelection?> {
        Binding(
            get: { library.sidebarSelection },
            set: { if let selection = $0 { library.sidebarSelection = selection } }
        )
    }

    private var sidebarFooter: some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider()
            if let last = library.lastInboxImport {
                Text("Inbox checked \(last.formatted(date: .omitted, time: .shortened))")
            } else {
                Text("Inbox not checked yet")
            }
            SyncFooterContent(
                status: SyncFooterStatus(paired: pairing.paired, phase: sync.phase,
                                         lastSynced: sync.lastSynced, notice: sync.notice,
                                         lastBackedUp: sync.lastBackedUp, backupNotice: sync.backupNotice),
                onSync: pairing.paired == nil ? nil : { sync.sync() },
                onPair: { showPairing = true })
            SigningFooterLine(expiry: signingExpiryDate)
            Text(InstalledBuild(info: Bundle.main.infoDictionary ?? [:]).line)
        }
        .font(Theme.meta)
        .foregroundStyle(Theme.text2)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Theme.surface2)
    }

    // MARK: - Detail

    /// The detail column: a stable frame that holds the toolbar, search and refresh, with one page inside it per
    /// folder. Opening a folder or going back swaps the page with the folder transition (EP81, `FolderTransition`);
    /// a sidebar change swaps it instantly. The frame clips the slide, so a page never draws over the sidebar.
    private var detail: some View {
        ZStack {
            page
                .id(pageKey)
                .transition(.folderPage(library))
                .zIndex(FolderTransition.layer(subject: library.selectedSubject, path: library.folderPath))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .animation(FolderTransition.animation(for: library.folderMotion, reduceMotion: reduceMotion), value: pageKey)
        .background(Theme.bg)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // The system sidebar toggle is the only one; Import PDF lives only here (P2).
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu(library.sortOrder.label) {
                    ForEach(LibrarySortOrder.allCases, id: \.self) { order in
                        Button(order.label) { library.sortOrder = order }
                    }
                }
                .disabled(library.isImporting)
                // Tap files the Inbox; the menu also holds pairing (design 5.6: the iPad scans from this menu).
                Menu {
                    Button("File Inbox", systemImage: "tray") { Task { await library.fileInbox() } }
                        .disabled(library.isImporting)
                    if pairing.paired != nil {
                        Button("Sync now", systemImage: "arrow.triangle.2.circlepath") { sync.sync() }
                            .disabled(sync.isSyncing)
                    }
                    if pairing.paired == nil {
                        Button("Pair with Mac…", systemImage: "qrcode.viewfinder") { showPairing = true }
                    } else {
                        Button("Pair with a different Mac…", systemImage: "qrcode.viewfinder") { showPairing = true }
                        Button("Forget Mac…", systemImage: "xmark.circle", role: .destructive) { confirmForget = true }
                    }
                    // EP145: the picture the iPad's own projector shows in the library and while paused.
                    StudentBackdropRows(backdrop: presentation.backdrop) { showBackdropPicker = true }
                } label: {
                    Label("File Inbox", systemImage: "tray")
                } primaryAction: {
                    guard !library.isImporting else { return }
                    Task { await library.fileInbox() }
                }
                if library.isImporting {
                    ProgressView()
                } else {
                    // EP188: + is GoodNotes' New: a grid notebook to teach on, Recording Pages to record on (EP195), or Import PDF (EP165).
                    Menu {
                        Button("Grid Notebook", systemImage: "squareshape.split.3x3") { startGridNotebook() }
                        Button("Recording Pages", systemImage: "rectangle.leadinghalf.inset.filled") { startRecordingPages() }
                        Button("Import PDF", systemImage: "square.and.arrow.down") { startImport() }
                    } label: {
                        Label("New", systemImage: "plus")
                    }
                }
            }
        }
        .searchable(text: $library.searchText, placement: .toolbar, prompt: searchPrompt)
        .task { await library.refresh() }
    }

    /// Which page the detail column shows. A new key is a new page, which arrives with the folder transition.
    private var pageKey: LibraryPageKey {
        LibraryPageKey(sidebar: library.sidebarSelection, subject: library.selectedSubject, path: library.folderPath)
    }

    /// One folder's page: its header, banners and grid.
    private var page: some View {
        ScrollViewReader { proxy in
            pageScroll
                .onAppear {
                    // After Back or a breadcrumb, the parent starts with the folder the user came out of in view.
                    guard let folder = library.takeFolderToReveal() else { return }
                    var instant = Transaction()
                    instant.disablesAnimations = true
                    withTransaction(instant) { proxy.scrollTo(folder) }
                }
        }
        .background(Theme.bg)
        .refreshable { await library.fileInbox() }
    }

    private var pageScroll: some View {
        // Worked out once per page: it walks every document, so a large library pays for it once, not per use.
        let listing = library.listing
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    if !library.showingArchived && !library.folderPath.isEmpty {
                        breadcrumb
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        if !library.showingArchived && !library.folderPath.isEmpty {
                            Button { library.closeFolder() } label: {
                                Image(systemName: "chevron.left")
                                    .font(.system(size: 22, weight: .semibold))
                                    .foregroundStyle(Theme.accent)
                                    .frame(minWidth: 32, minHeight: 32)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Back to \(backTitle)")
                            .accessibilityIdentifier("library-folder-back")
                        }
                        Text(detailTitle)
                            .font(Theme.libraryLargeTitle)
                            .foregroundStyle(Theme.text)
                            .lineLimit(2)
                    }
                    Text(detailSubline(listing))
                        .font(.system(size: 15))
                        .foregroundStyle(Theme.text2)
                }
                .padding(.horizontal, 24)
                .padding(.top, 8)

                if presentation.otherDisplayAttached && presentation.externalSceneCount == 0 {
                    HStack(spacing: 8) {
                        Image(systemName: "rectangle.on.rectangle.slash")
                        Text("Another screen is showing this iPad. Private answers are hidden.")
                        Spacer()
                    }
                    .font(Theme.meta)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(Theme.warnSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .foregroundStyle(Theme.warn)
                    .padding(.horizontal, 24)
                } else if presentation.externalSceneCount > 0 {
                    HStack(spacing: 8) {
                        Image(systemName: "display")
                        Text("Student display connected. Stay in Ember Slate while sharing.")
                        Spacer()
                    }
                    .font(Theme.meta)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 24)
                }

                SigningDetailBanner(expiry: signingExpiryDate)

                if let error = library.errorMessage {
                    HStack {
                        Image(systemName: "exclamationmark.triangle")
                        Text(error)
                        Spacer()
                        if library.canRetryError {
                            Button("Retry") { Task { await library.retryFailedOperation() } }
                        }
                        Button("Dismiss") { library.dismissError() }
                    }
                    .font(Theme.meta)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(Theme.dangerSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .foregroundStyle(Theme.danger)
                    .padding(.horizontal, 24)
                }

                if library.isImporting && listing.folders.isEmpty && listing.worksheets.isEmpty {
                    HStack {
                        ProgressView("Importing")
                            .tint(Theme.accent)
                    }
                    .frame(maxWidth: .infinity, minHeight: 200)
                } else if listing.worksheets.isEmpty && library.isSearching {
                    noSearchResults
                } else if listing.folders.isEmpty && listing.worksheets.isEmpty {
                    emptyState
                } else {
                    // Top-aligned, so folder names and worksheet titles start level across a row.
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 22, alignment: .top)], spacing: 26) {
                        ForEach(listing.folders) { folder in
                            Button { library.openFolder(folder) } label: { FolderCard(folder: folder) }
                                .buttonStyle(.plain)
                                .id(folder.id)
                        }
                        ForEach(listing.worksheets) { record in
                            LibraryCardCell(record: record, library: library, thumbnails: thumbnails,
                                            location: cardLocation(for: record),
                                            onOpen: { navigator.openFromCard(record.id, reduceMotion: reduceMotion) })
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 24)
                }
            }
        }
    }

    private var detailTitle: String {
        if library.showingArchived { return "Archived" }
        return library.folderPath.last ?? library.selectedSubject ?? "All subjects"
    }

    /// Where Back goes: the parent folder, or the subject.
    private var backTitle: String {
        library.folderPath.dropLast().last ?? library.selectedSubject ?? "All subjects"
    }

    private func detailSubline(_ listing: LibraryListing) -> String {
        let order = library.sortOrder.sublineLabel
        let count = listing.worksheets.count
        if library.isSearching {
            let total = listing.scopeCount
            return "\(count) of \(total) \(total == 1 ? "worksheet" : "worksheets") · \(order)"
        }
        var parts: [String] = []
        let folders = listing.folders.count
        if folders > 0 { parts.append("\(folders) \(folders == 1 ? "folder" : "folders")") }
        if count > 0 || folders == 0 { parts.append("\(count) \(count == 1 ? "worksheet" : "worksheets")") }
        return (parts + [order]).joined(separator: " · ")
    }

    /// Where a search looks: the open folder (and the folders below it), the subject, all subjects or Archived.
    private var searchScopeName: String {
        if library.showingArchived { return "Archived" }
        return library.folderPath.last ?? library.selectedSubject ?? "all subjects"
    }

    private var searchPrompt: String { "Search \(searchScopeName)" }

    /// The visible path: the subject, then each folder; every level but the open one can be tapped.
    private var breadcrumb: some View {
        let subject = library.selectedSubject ?? ""
        let levels = [subject] + library.folderPath
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Array(levels.enumerated()), id: \.offset) { index, name in
                    if index > 0 {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.text3)
                            .accessibilityHidden(true)
                    }
                    if index < levels.count - 1 {
                        Button(name) { library.showFolder(depth: index) }
                            .buttonStyle(.plain)
                            .foregroundStyle(Theme.accent)
                    } else {
                        Text(name).foregroundStyle(Theme.text2)
                    }
                }
            }
            .font(.system(size: 15, weight: .medium))
            .lineLimit(1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Path")
        .accessibilityIdentifier("library-breadcrumb")
    }

    /// A card's folder line: shown only when it is listed outside its own folder, in search results and Archived.
    /// Inside a subject it starts below the searched folder ("Alkanes › Tutorial"); from All subjects and Archived it
    /// starts at the subject.
    private func cardLocation(for record: DocumentRecord) -> String? {
        guard library.isSearching || library.showingArchived else { return nil }
        let folders = LibraryFolders.folders(of: record.source)
        guard !library.showingArchived, library.selectedSubject != nil else {
            return ([record.subject] + folders.filter { !$0.hasPrefix("_") }).joined(separator: " › ")
        }
        let below = folders.dropFirst(library.folderPath.count).filter { !$0.hasPrefix("_") }
        return below.isEmpty ? detailTitle : below.joined(separator: " › ")
    }

    private var noSearchResults: some View {
        VStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 46))
                .foregroundStyle(Theme.text3)
            Text("No results for \u{201C}\(LibraryController.normalizedQuery(library.searchText))\u{201D}")
                .font(.system(.title3, design: .serif).weight(.semibold))
                .foregroundStyle(Theme.text)
                .multilineTextAlignment(.center)
            Text(library.folderPath.isEmpty || library.showingArchived
                 ? "Search looks at worksheet titles in \(searchScopeName)."
                 : "Search looks at worksheet titles in \(searchScopeName) and the folders inside it.")
                .font(Theme.meta)
                .foregroundStyle(Theme.text2)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 320)
        .padding(.horizontal, 24)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "folder")
                .font(.system(size: 46))
                .foregroundStyle(Theme.text3)
            Text(library.showingArchived ? "No archived worksheets" : "No worksheets yet")
                .font(.system(.title3, design: .serif).weight(.semibold))
                .foregroundStyle(Theme.text)
            Text(library.showingArchived
                 ? "Archived worksheets appear here."
                 : "Start a grid notebook or import a PDF with +, or let the Mac drop them into the Inbox overnight.")
                .font(Theme.meta)
                .foregroundStyle(Theme.text2)
                .multilineTextAlignment(.center)
            if !library.showingArchived {
                HStack(spacing: 12) {
                    Button("New Grid Notebook") { startGridNotebook() }
                    Button("Import PDF") { startImport() }
                }
                .font(.system(.body, weight: .semibold))
                .buttonStyle(EmptyStateButtonStyle())
                .disabled(library.isImporting)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 320)
        .padding(.horizontal, 24)
    }

    /// The open tabs as the worksheet header shows them (EP119), each by its notebook's own title, as its card shows it.
    private var editorTabs: EditorTabs {
        let navigator = navigator
        let library = library
        return EditorTabs(bar: {
                              let titles = Dictionary(library.documents.map { ($0.id, LibraryFolders.ownTitle(of: $0)) },
                                                      uniquingKeysWith: { first, _ in first })
                              return navigator.tabs.ids.compactMap { id in
                                  titles[id].map { NotebookTabBar.Tab(id: id, title: $0) }
                              }
                          },
                          select: { id in navigator.switchTo(id) },
                          close: { id, pageFrame in navigator.closeTab(id, pageFrame: pageFrame, reduceMotion: reduceMotion) },
                          scroll: navigator.tabBarScroll)
    }

    /// Once per launch, after the library first loads: reopen the worksheet left open last time.
    private func reopenLastWorksheet() {
        guard !checkedLastWorksheet else { return }
        checkedLastWorksheet = true
        navigator.reopen(LastWorksheet.documentToReopen(storedID: lastWorksheet.storedID,
                                                        documents: library.documents))
    }

}

/// Which worksheet is open over the library, and the move between them (EP87). A card tap opens with the GoodNotes zoom
/// (`DocumentTransition`); a launch reopen just appears; Back closes with the page shrinking and fading over the
/// library. The worksheet stays on the library's navigation stack, so the folder and its scroll position are untouched
/// underneath; only the system slide is replaced.
/// Observable (not ObservableObject) because the split view and the navigation stack write their bindings into it
/// during view updates.
@MainActor @Observable
final class WorksheetNavigator {
    var openWorksheet: UUID?
    /// Whether the open worksheet came from a card tap, and so zooms in. A launch reopen does not.
    private(set) var openedFromCard = false
    var columns = LibraryColumnState()
    /// The notebooks open as tabs (EP119). They stay open when the library is shown, and across launches.
    private(set) var tabs: NotebookTabList
    @ObservationIgnored private let tabStore: NotebookTabStore
    /// Where the tab bar is scrolled, across editors (EP207).
    @ObservationIgnored let tabBarScroll = NotebookTabBarScroll()
    /// Covers the leaving screen while the transition plays.
    @ObservationIgnored let cover = DocumentTransitionCover()
    /// Whether a switch is keeping UIKit animations off until it has reached UIKit.
    @ObservationIgnored private var holdingAnimations = false

    init(tabStore: NotebookTabStore = NotebookTabStore()) {
        self.tabStore = tabStore
        tabs = tabStore.load()
    }

    /// A card tap. The editor is pushed in this same update, without the slide, so it starts loading exactly as soon
    /// as a push did. The notebook becomes a tab, or its tab comes forward (EP119).
    func openFromCard(_ id: UUID, reduceMotion: Bool) {
        guard openWorksheet == nil else { return }
        openTab(id)
        tabBarScroll.reveal(id)
        cover.coverOpening(reduceMotion: reduceMotion)
        switchInstantly {
            openedFromCard = true
            // Hide the sidebar now, under the cover, so it does not slide away over the zooming page.
            columns.worksheetOpened()
            openWorksheet = id
        }
    }

    /// The worksheet left open when EmberPad last quit.
    func reopen(_ id: UUID?) {
        if let id {
            openTab(id)
            tabBarScroll.reveal(id)
        }
        openedFromCard = false
        openWorksheet = id
    }

    /// A tap on another notebook's tab (EP119): its editor takes the place of this one at once, with no transition,
    /// as GoodNotes switches tabs. The leaving editor has already landed its ink, and the tab bar stays where it is
    /// (EP207). Returns false when nothing switched.
    @discardableResult
    func switchTo(_ id: UUID) -> Bool {
        guard let current = openWorksheet, current != id, tabs.contains(id) else { return false }
        tabBarScroll.stay()
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) {
            openedFromCard = false
            openWorksheet = id
        }
        return true
    }

    /// A tab's close button (EP119). Closing a tab behind the one in front only takes it off the bar. Closing the one
    /// in front shows the tab beside it, or the library when it was the last; that editor has already landed its ink.
    /// `pageFrame` is the editor's page area in window coordinates, for the close transition. Returns false when
    /// the notebook in front stays.
    @discardableResult
    func closeTab(_ id: UUID, pageFrame: CGRect, reduceMotion: Bool) -> Bool {
        guard tabs.contains(id) else { return false }
        let next = tabs.close(id, active: openWorksheet)
        tabStore.save(tabs)
        guard id == openWorksheet else { return false }
        if let next {
            guard switchTo(next) else { return false }
            // The tab beside the closed one comes forward without a tap on it: the least scroll shows it (EP207).
            tabBarScroll.reveal(next)
            return true
        }
        close(pageFrame: pageFrame, reduceMotion: reduceMotion)
        return true
    }

    /// Keeps only the tabs of notebooks still in the library as Student worksheets outside Archived (EP119).
    func keepTabs(_ documents: [DocumentRecord]) {
        // A library that failed to load reads as empty: its tabs wait for it rather than being dropped.
        guard !documents.isEmpty else { return }
        var kept = tabs
        kept.keepOnly(documents, pinned: openWorksheet)
        guard kept != tabs else { return }
        tabs = kept
        tabStore.save(tabs)
    }

    private func openTab(_ id: UUID) {
        guard !tabs.contains(id) else { return }
        tabs.open(id)
        tabStore.save(tabs)
    }

    /// Back from the worksheet: the library returns at once under the closing editor, which fades and shrinks away.
    /// `pageFrame` is the editor's page area in window coordinates.
    func close(pageFrame: CGRect, reduceMotion: Bool) {
        guard openWorksheet != nil else { return }
        cover.coverClosing(pageFrame: pageFrame, reduceMotion: reduceMotion)
        switchInstantly {
            columns.worksheetClosed()
            openWorksheet = nil
        }
    }

    /// Makes `change` without the navigation slide or the sidebar's slide. SwiftUI's `disablesAnimations` alone does
    /// not reach the UIKit navigation controller every time, so UIKit animations are also off until the change has
    /// reached UIKit: until the editor has appeared or gone (`editorSwitched`). Both callers change `openWorksheet`, so
    /// it always does, however long the editor takes to load. The covers' fades were added before, so they still run.
    private func switchInstantly(_ change: () -> Void) {
        var instant = Transaction()
        instant.disablesAnimations = true
        UIView.setAnimationsEnabled(false)
        holdingAnimations = true
        withTransaction(instant, change)
    }

    /// The editor appeared (on open) or went (on close), so the switch has reached UIKit. SwiftUI can hand a switch to
    /// UIKit a frame after it was made, and the main queue can turn in between: animations turned back on at that turn
    /// let UIKit slide the editor in and the sidebar away, past the cover and over the zooming page (EP107: about one
    /// open in five in the hosted tests). The sidebar is hidden or shown in the same update as the editor appears or
    /// goes, so animations come back on at the main queue's next turn.
    func editorSwitched() {
        guard holdingAnimations else { return }
        DispatchQueue.main.async {
            self.holdingAnimations = false
            UIView.setAnimationsEnabled(true)
        }
    }
}

/// The library split view's column visibility (P2: the worksheet gets the whole screen).
///
/// Opening a worksheet hides the sidebar in both orientations; Back restores what the
/// library showed before. A size-class change while a worksheet is open only updates what
/// Back restores, so rotating never brings the sidebar back over the page.
struct LibraryColumnState: Equatable {
    var visibility: NavigationSplitViewVisibility = .all
    private(set) var isWorksheetOpen = false
    private var restoreVisibility: NavigationSplitViewVisibility?

    mutating func sizeClassChanged(to sizeClass: UserInterfaceSizeClass?) {
        let natural: NavigationSplitViewVisibility = sizeClass == .compact ? .detailOnly : .all
        if isWorksheetOpen { restoreVisibility = natural } else { visibility = natural }
    }

    mutating func worksheetOpened() {
        guard !isWorksheetOpen else { return }
        isWorksheetOpen = true
        restoreVisibility = visibility
        visibility = .detailOnly
    }

    /// The worksheet header's sidebar button: shows the library sidebar beside the
    /// worksheet, or hides it again. Back still restores what the library showed before.
    mutating func toggleSidebar() {
        guard isWorksheetOpen else { return }
        visibility = visibility == .detailOnly ? .all : .detailOnly
    }

    mutating func worksheetClosed() {
        guard isWorksheetOpen else { return }
        isWorksheetOpen = false
        if let restoreVisibility { visibility = restoreVisibility }
        restoreVisibility = nil
    }
}

/// The footer's rows, worked out from values so it renders from synthetic fixtures too (screenshot tests)
/// as well as the live client. Sync now always matches the paired state: shown only when a pairing exists.
struct SyncFooterContent: View {
    let status: SyncFooterStatus
    var onSync: (() -> Void)?
    var onPair: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Label(status.phaseText ?? "Mac sync", systemImage: status.phaseSymbol)
                    .font(Theme.meta)
                    .foregroundStyle(Theme.text2)
                Spacer()
                if let onSync {
                    Button("Sync now", action: onSync)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .tint(Theme.accent)
                        .disabled(status.isBusy)
                } else {
                    Button("Pair with Mac…", action: onPair)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .tint(Theme.accent)
                }
            }
            .accessibilityElement(children: .combine)
            if let fraction = status.stepFraction {
                ProgressView(value: fraction)
                    .tint(Theme.accent)
                    .accessibilityLabel("Sync progress")
            }
            if let last = status.lastSyncedLine {
                Text(last).font(Theme.meta).foregroundStyle(Theme.text2)
            }
            if let notice = status.notice {
                Text(notice).font(Theme.meta).foregroundStyle(Theme.danger)
            }
            // EP-33: the ink backup has its own line, so it never reads as a failed sync.
            if let backup = status.backupLine {
                Text(backup).font(Theme.meta).foregroundStyle(Theme.text3)
            }
        }
    }
}

/// Everything the sync footer shows, worked out from values so it renders from synthetic fixtures too
/// (screenshot tests) as well as the live client.
struct SyncFooterStatus {
    let paired: PairingController.Paired?
    /// The symbol and short line for what sync is doing right now, or nil while idle and unpaired.
    let phaseText: String?
    let phaseSymbol: String
    let stepFraction: Double?
    /// The last completed sync, or the paired-but-never-synced line.
    let lastSyncedLine: String?
    /// Plain short error copy for what the last sync could not do: Mac not found, a pairing that no longer
    /// matches, or a transfer that did not finish.
    let notice: String?
    /// EP-33: the ink backup's own line (last backup, or why it did not finish), so it never reads as a failed sync.
    let backupLine: String?
    let isBusy: Bool

    init(paired: PairingController.Paired?, phase: SyncClient.Phase, lastSynced: Date?, notice: String?,
         lastBackedUp: Date? = nil, backupNotice: String? = nil) {
        self.paired = paired
        if case .idle = phase { isBusy = false } else { isBusy = true }
        if case .idle = phase { self.notice = notice } else { self.notice = nil }
        if let backupNotice, case .idle = phase {
            backupLine = backupNotice
        } else if let lastBackedUp {
            backupLine = "Ink backed up to your Mac \(lastBackedUp.formatted(date: .abbreviated, time: .shortened))."
        } else {
            backupLine = nil
        }
        lastSyncedLine = paired.map { SyncClient.lastSyncedCopy(synced: lastSynced, shortID: $0.shortID) }
        switch phase {
        case .idle:
            phaseText = paired == nil ? nil : "Mac sync"
            phaseSymbol = "arrow.triangle.2.circlepath"
            stepFraction = nil
        case .connecting:
            phaseText = "Looking for your Mac…"
            phaseSymbol = "wifi"
            stepFraction = nil
        case .downloading(let progress):
            phaseText = progress.filesTotal == 0 ? "Checking the library…" : "Receiving \(min(progress.filesDone + 1, progress.filesTotal)) of \(progress.filesTotal)"
            phaseSymbol = "arrow.down.circle"
            stepFraction = progress.filesTotal == 0 ? nil : progress.fraction
        case .filing:
            phaseText = "Filing worksheets…"
            phaseSymbol = "tray.and.arrow.down"
            stepFraction = nil
        case .backingUp:
            phaseText = "Backing up ink to your Mac…"
            phaseSymbol = "arrow.up.circle"
            stepFraction = nil
        }
    }
}

private struct SidebarSelectRow: View {
    let title: String
    let systemImage: String
    let count: Int
    let selected: Bool

    var body: some View {
        HStack {
            Image(systemName: systemImage)
                .font(.system(size: 18))
                .foregroundStyle(selected ? Theme.onAccent : (systemImage == "folder" ? Theme.accent : Theme.text2))
            Text(title)
            Spacer()
            Text("\(count)")
                .font(Theme.meta)
                .foregroundStyle(selected ? Theme.onAccent : Theme.text3)
        }
        .foregroundStyle(selected ? Theme.onAccent : Theme.text)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(selected ? Theme.accent : Color.clear,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .background(SidebarCellChrome())
    }
}

private struct LibraryCardCell: View {
    let record: DocumentRecord
    @ObservedObject var library: LibraryController
    @ObservedObject var thumbnails: ThumbnailCache
    var location: String? = nil
    /// Opens the worksheet with the document transition (EP87).
    var onOpen: () -> Void = {}
    @StateObject private var flattenedExport = FlattenedExportModel()
    /// EP188: a grid notebook's Rename… and Delete….
    @State private var renaming = false
    @State private var draftTitle = ""
    @State private var confirmDelete = false
    @State private var moving = false

    var body: some View {
        // Subscribes the card to thumbnail arrivals for this document version.
        let _ = thumbnails.revision(for: record.id)
        Button(action: onOpen) {
            WorksheetCard(record: record, thumbnail: thumbnails.cachedImage(for: record), location: location)
        }
        .buttonStyle(.plain)
        .contextMenu {
            if record.isGridNotebook {
                // EP188: a grid notebook is the teacher's own, on this iPad only: renamed and deleted here, never archived.
                Button("Rename…", systemImage: "pencil") {
                    draftTitle = record.title
                    renaming = true
                }
                Button("Delete…", systemImage: "trash", role: .destructive) { confirmDelete = true }
            } else if library.showingArchived {
                // A copy below a hidden source folder stays under Archived even when restored, so it offers no Unarchive.
                if record.status == .archived && !LibraryFolders.isUnderHiddenSourceFolder(record.source) {
                    Button("Unarchive", systemImage: "arrow.uturn.backward") {
                        Task { await library.unarchiveDocument(record.id) }
                    }
                }
            } else {
                Button("Archive", systemImage: "archivebox") {
                    Task { await library.archiveDocument(record.id) }
                }
            }
            if record.canMoveToFolder {
                Button("Move to Folder", systemImage: "folder") { moving = true }
            }
            Menu {
                ExportInkChoiceRows { ink in flattenedExport.export(record.id, ink: ink, library: library) }
            } label: {
                Label("Export flattened PDF", systemImage: "square.and.arrow.up")
            }
            .disabled(record.role != .student || flattenedExport.isExporting)
        }
        .sheet(isPresented: $moving) {
            MoveToFolderSheet(record: record, library: library)
        }
        .alert(record.isRecordingPages ? "Rename Recording Pages" : "Rename Grid Notebook", isPresented: $renaming) {
            TextField("Name", text: $draftTitle)
            Button("Cancel", role: .cancel) {}
            Button("Rename") { Task { await library.renameGridNotebook(record.id, to: draftTitle) } }
        }
        .confirmationDialog("Delete \u{201C}\(record.title)\u{201D}?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button(record.isRecordingPages ? "Delete Recording Pages" : "Delete Grid Notebook", role: .destructive) {
                Task { await library.deleteGridNotebook(record.id) }
            }
        } message: {
            Text(record.isRecordingPages
                 ? "Its pages and ink are deleted from this iPad. Recording Pages are never sent to your Mac, so there is no other copy."
                 : "Its pages and ink are deleted from this iPad. Grid notebooks are never sent to your Mac, so there is no other copy.")
        }
        .flattenedExportSheet(flattenedExport)
        .task(id: ThumbnailCache.key(for: record)) {
            await thumbnails.thumbnail(for: record)
        }
    }
}

/// The empty library's buttons: accent capsules, as Import PDF's was.
private struct EmptyStateButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 20).padding(.vertical, 10)
            .background(Theme.accent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .foregroundStyle(Theme.onAccent)
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

// MARK: - Signing

private struct SigningFooterLine: View {
    let expiry: Date?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let status = SigningStatus(expirationDate: expiry, now: context.date)
            Group {
                if let expiry {
                    Text("Signed until \(expiry.formatted(date: .abbreviated, time: .shortened))")
                } else {
                    Text("Signing expiry unknown")
                }
            }
            .foregroundStyle(signingColor(for: status))
        }
    }

    private func signingColor(for status: SigningStatus) -> Color {
        switch status {
        case .urgent, .expired: return Theme.danger
        case .warning: return Theme.warn
        case .valid, .unknown: return Theme.text2
        }
    }
}

private struct SigningDetailBanner: View {
    let expiry: Date?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let status = SigningStatus(expirationDate: expiry, now: context.date)
            if status == .warning || status == .urgent {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                    VStack(alignment: .leading, spacing: 4) {
                        if status == .warning {
                            Text("Ember Slate stops opening in 2 days.")
                                .font(.system(.body, weight: .semibold))
                        } else {
                            Text("Ember Slate stops opening tonight at \(expiry?.formatted(date: .omitted, time: .shortened) ?? "expiry").")
                                .font(.system(.body, weight: .semibold))
                        }
                        Text("Keep the iPad on home Wi-Fi near the Mac tonight so it can renew. Your ink is safe either way.")
                            .font(Theme.meta)
                    }
                    Spacer()
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(status == .warning ? Theme.warnSoft : Theme.dangerSoft,
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .foregroundStyle(status == .warning ? Theme.warn : Theme.danger)
                .padding(.horizontal, 24)
            }
        }
    }
}

/// What the library's detail column is showing; a change is a page change for the folder transition (EP81).
struct LibraryPageKey: Hashable {
    var sidebar: LibrarySidebarSelection
    var subject: String?
    var path: [String]
}

/// A flat breadcrumb list keeps every existing destination reachable without creating folders.
private struct MoveToFolderSheet: View {
    let record: DocumentRecord
    @ObservedObject var library: LibraryController
    @Environment(\.dismiss) private var dismiss
    @State private var collision: LibraryFolderItem?
    @State private var isMoving = false

    var body: some View {
        NavigationStack {
            List(library.moveDestinations) { folder in
                Button {
                    Task { await move(to: folder) }
                } label: {
                    Label(([folder.subject] + folder.path).joined(separator: " › "), systemImage: "folder")
                }
                .disabled(isMoving || (folder.subject == record.subject && folder.path == LibraryFolders.folders(of: record.source)))
            }
            .navigationTitle("Move to Folder")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(isMoving) }
            }
            .alert("A worksheet with this name is already here", isPresented: Binding(
                get: { collision != nil }, set: { if !$0 { collision = nil } }
            ), presenting: collision) { folder in
                Button("Cancel", role: .cancel) { collision = nil }
                Button("Keep Both") { Task { await move(to: folder, keepBoth: true) } }
            } message: { folder in
                Text("\(record.title) already exists in \(([folder.subject] + folder.path).joined(separator: " › ")). Keep both gives the moved worksheet a numbered name. Both copies keep their pages and ink.")
            }
        }
    }

    private func move(to folder: LibraryFolderItem, keepBoth: Bool = false) async {
        isMoving = true
        let completed = await library.moveDocument(record.id, to: folder, keepBoth: keepBoth)
        isMoving = false
        if completed { dismiss() } else { collision = folder }
    }
}
