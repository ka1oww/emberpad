import SwiftUI
import PDFKit
import PencilKit
import EmberSyncKit

@MainActor
protocol WorksheetPageRenderer: AnyObject {
    var viewController: UIViewController { get }
    /// Called on the main actor whenever the page under the viewport centre changes.
    var onPageChange: ((Int) -> Void)? { get set }
    func undo()
    func redo()
    /// Scrolls the worksheet so page `index` (zero-based) is at the top of the viewport.
    func goToPage(_ index: Int)
    /// Sets the PencilKit tool on every page canvas, called through `ToolState.onToolChange`.
    func apply(_ tool: any PKTool)
    /// Turns touch and Pencil input on the pages off while a page edit saves (EP61), and back on if it fails.
    func setPageInput(_ enabled: Bool)
    /// A page edit replaced this renderer: drop its undo history, which names pages by their old positions.
    func retire()
    /// Read-only mode (EP63): no Pencil or touch input changes the ink or the selection while it is on; scrolling and
    /// zooming still work.
    func setReadOnly(_ readOnly: Bool)
    /// Highlights the search matches on their pages, `current` (an index into `matches`) more strongly (EP63). An
    /// empty list clears them.
    func highlightSearch(_ matches: [PDFSelection], current: Int?)
    /// Scrolls the worksheet to show a search match.
    func reveal(_ match: PDFSelection)
    /// The page to show first, before the view has appeared. Wins over a remembered position.
    var startPage: Int? { get set }
    /// EP121: the store the worksheet's position is remembered in, set before the view appears.
    var readingPositions: ReadingPositions? { get set }
    /// More › Clear Page (EP120): removes all the ink on page `index` (zero-based) as one undo step, keeping the page.
    func clearInk(onPage index: Int)
    /// More › Clear All Ink (EP159): removes all the ink on every page of the worksheet as one undo step, keeping every
    /// page, so the worksheet is back to its original paper for reteaching.
    func clearAllInk(undoManager: UndoManager?)
    /// EP119: lands every stroke and ink change in flight, then takes no more input, before the worksheet leaves the
    /// screen for another tab.
    func landInkBeforeLeaving(timeout: TimeInterval) async
    /// EP153: the lasso's Teach, which the editor carries out. Nil offers no Teach.
    var onTeach: ((TeachRequest) -> Void)? { get set }
    /// EP153: the page edit that opened these pages, undone once every ink step is.
    var pageUndo: PageUndo? { get set }
    /// EP153: how far above `startPage`'s top the view lands, so the top of the page shows below the floating palette.
    var startPageLeadIn: CGFloat { get set }
    /// EP196: `startPage` is a Teach (Recording) page: the view lands with its question's top at the top of the
    /// recording column instead.
    var startPageInRecordingColumn: Bool { get set }
}

/// EP153: a page edit's undo, kept below the ink's undo steps rather than among them: landing ink pops and drops
/// steps that change no drawing, which a page edit's step would look like. `perform` returns whether it was carried
/// out (no other page edit was under way).
struct PageUndo {
    let name: String
    /// The page the edit made, which undo must be on for the edit to be undone.
    let page: Int
    let perform: @MainActor () -> Bool
}

/// This is the replacement point for report option B. Ink and persistence belong to DocumentSession.
@MainActor
enum PageRendererFactory {
    static func make(session: DocumentSession, student: StudentDisplayModel, tools: ToolState,
                     focusMode: WorksheetFocusMode? = nil) -> any CopyFlipRenderer {
        PDFOverlayPageController(session: session, student: student, tools: tools, focusMode: focusMode)
    }
}

struct PageRendererHost: UIViewControllerRepresentable {
    let renderer: any WorksheetPageRenderer
    func makeUIViewController(context: Context) -> UIViewController { renderer.viewController }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
}

/// EP177: the Teacher button's words.
enum CopyFlipText {
    static let buttonIdentifier = "TeacherCopyFlip"
    static func buttonLabel(shown: ClassCopy) -> String { shown == .teacher ? "Back to Student copy" : "Teacher copy" }
    static let buttonHint = "Swaps the Student and Teacher copies between the page and the slide-over"
}

/// Which look the nav-bar share pill takes (design 5.2). Pure mapping, so tests
/// cover every state without a scene.
enum SharePillState: Equatable {
    case notSharing
    case sharing
    /// Another screen shows the whole iPad screen (mirroring), so the answers are hidden.
    case mirrored
    case paused

    /// Screen Recording alone attaches no screen and reads as not sharing (EP54).
    static func current(otherDisplayAttached: Bool, externalSceneCount: Int, mainSceneActive: Bool) -> SharePillState {
        if !mainSceneActive { return .paused }
        if externalSceneCount > 0 { return .sharing }
        if otherDisplayAttached { return .mirrored }
        return .notSharing
    }

    /// Whether the header shows a pill beside the student-view icon. Only sharing and
    /// paused do: not sharing is the bare icon, and capture says nothing in the app
    /// because iPadOS shows its own indicator (EP54). While mirrored the answers stay
    /// hidden all the same (`PresentationPolicy`).
    var showsHeaderPill: Bool {
        switch self {
        case .sharing, .paused: true
        case .notSharing, .mirrored: false
        }
    }

    var accessibilityText: String {
        switch self {
        case .notSharing: "Not sharing"
        case .sharing: "Sharing. Students see: worksheet only"
        case .mirrored: "Screen mirrored. Answers hidden"
        case .paused: "Students see: Paused"
        }
    }
}

/// The nav-bar share pill. Tapping it opens the More menu's Sharing section.
struct SharePillLabel: View {
    let state: SharePillState
    /// Portrait shortens the sharing pill to "Sharing" (design 5.2).
    var short = false
    /// EP177: the class sees the Teacher copy the worksheet is flipped to.
    var classCopy = ClassCopy.student

    var body: some View {
        Text(title)
            .font(Theme.meta)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(background, in: Capsule())
            .foregroundStyle(foreground)
    }

    private var title: String {
        switch state {
        case .notSharing: "Not sharing"
        case .sharing where classCopy == .teacher: short ? "Sharing" : "● Students see: Teacher copy"
        case .sharing: short ? "Sharing" : "● Students see: worksheet only"
        case .mirrored: "● Screen mirrored · answers hidden"
        case .paused: "Students see: Paused"
        }
    }

    private var background: Color {
        switch state {
        case .notSharing, .paused: Theme.surface2
        case .sharing: Theme.okSoft
        case .mirrored: Theme.danger
        }
    }

    private var foreground: Color {
        switch state {
        case .notSharing, .paused: Theme.text2
        case .sharing: Theme.ok
        case .mirrored: .white
        }
    }
}

/// The Sharing section shared by the share pill menu and the More menu: the two student-view framings, the
/// current one checkmarked (design 5.5). There is deliberately no Mirror Entire Screen.
struct WorksheetSharingRows: View {
    @Binding var framing: StudentFraming
    var body: some View {
        Section("Sharing") {
            Picker("Student view framing", selection: $framing) {
                ForEach(StudentFraming.allCases) { mode in Text(mode.title).tag(mode) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
    }
}

/// A small capsule naming the phase a disabled control arrives in.
struct PhaseTag: View {
    let text: String
    var body: some View {
        Text(text)
            .font(Theme.pageMeta)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Theme.surface2, in: Capsule())
            .foregroundStyle(Theme.text3)
    }
}

/// Where the page-thumbnail popover is anchored.
enum PagesPopoverSource: Equatable {
    case toolbar
    case pill
}

/// Page number, the page pill and the page-thumbnail popover for the nav bar.
@MainActor
final class PageChromeState: ObservableObject {
    @Published private(set) var currentPage = 0
    @Published private(set) var pagePillVisible = false
    /// The open page-thumbnail popover, if any. While it hangs off the pill, the pill stays put.
    @Published private(set) var pagesPopover: PagesPopoverSource?
    /// Scrolls the worksheet; the editor sets it once its renderer exists.
    var jumpToPage: ((Int) -> Void)?
    /// The header's Add Page popover is open (EP61).
    @Published var addPageOpen = false
    /// EP189: the Sharing menus' Ready to Teach screen is up.
    @Published var readyToTeachOpen = false
    /// Adds a page of this paper at the remembered position, as a tap on a recent paper does; the editor sets it.
    var addPage: ((PaperTemplate) -> Void)?
    /// More › Go to Page's number field is up (EP62).
    @Published var goToPageOpen = false
    /// More › Change Template's paper picker is up for the page in view (EP62).
    @Published var changeTemplateOpen = false
    /// More › Clear Page's confirmation is up for this zero-based page (EP120). It names the page it was asked for, so
    /// a scroll while it is up never clears another page.
    @Published var pageToClear: Int?
    /// More › Delete Page's confirmation is up for this page (EP192). It names the page by its id as well as its
    /// number, so a scroll while it is up never deletes another page.
    @Published var pageToDelete: DeletePage.Target?
    /// More › Clear All Ink's confirmation is up (EP159).
    @Published var clearAllInkOpen = false
    /// The page tools for the page in view, as their buttons call them; the editor sets them (EP62).
    var toggleBookmark: (() -> Void)?
    var rotatePage: ((_ clockwise: Bool) -> Void)?
    var changeTemplate: ((PaperTemplate) -> Void)?
    /// A thumbnail's menu or ribbon, as the Pages popover calls it.
    var pageAction: ((PageNavigatorAction) -> Void)?
    /// Read-only mode (EP63), GoodNotes' header toggle: the header greys, the tool row and undo/redo go, and the pages
    /// take no ink or page edits. It starts off each time a worksheet opens.
    @Published var readOnly = false
    private var pillTask: Task<Void, Never>?
    private let pillLifetime: Duration

    init(pillLifetime: Duration = .seconds(1.5)) { self.pillLifetime = pillLifetime }

    var pillPinned: Bool { pagesPopover == .pill }

    func notePageChange(_ page: Int) {
        currentPage = page
        pagePillVisible = true
        scheduleHide()
    }

    func openPages(from source: PagesPopoverSource) {
        pagesPopover = source
        if source == .pill {
            pillTask?.cancel()
            pagePillVisible = true
        }
    }

    /// Closing the pill's popover lets the pill fade as after a scroll.
    func closePages() {
        guard let source = pagesPopover else { return }
        pagesPopover = nil
        if source == .pill { scheduleHide() }
    }

    /// A tapped thumbnail: close the popover and jump to that page.
    func selectPage(_ index: Int) {
        closePages()
        jumpToPage?(index)
    }

    /// The binding a popover from `source` presents with.
    func isShowingPages(from source: PagesPopoverSource) -> Binding<Bool> {
        Binding(get: { [weak self] in self?.pagesPopover == source },
                set: { [weak self] shown in
                    guard let self else { return }
                    if shown { self.openPages(from: source) } else if self.pagesPopover == source { self.closePages() }
                })
    }

    private func scheduleHide() {
        pillTask?.cancel()
        guard !pillPinned else { return }
        let lifetime = pillLifetime
        pillTask = Task { [weak self] in
            try? await Task.sleep(for: lifetime)
            guard !Task.isCancelled else { return }
            self?.pagePillVisible = false
        }
    }

    func cancel() { pillTask?.cancel() }

    /// Lets go of every action the editor set (EP160). They capture the editor, which holds this object, the
    /// renderer and the open session, so the editor sets them again each time it installs a renderer.
    func detachEditor() {
        jumpToPage = nil
        addPage = nil
        toggleBookmark = nil
        rotatePage = nil
        changeTemplate = nil
        pageAction = nil
    }
}

/// What the editor shows and does with the open tabs (EP119).
struct EditorTabs {
    /// The tabs on the bar, in order. Read as the editor draws, so a tab closed behind it leaves the bar at once.
    let bar: () -> [NotebookTabBar.Tab]
    /// Shows another tab's notebook; false when nothing switched.
    let select: (UUID) -> Bool
    /// Closes a tab, with the page area in window coordinates for the close transition when it is the last; false
    /// when the notebook in front stays.
    let close: (UUID, CGRect) -> Bool
    /// Where the tab bar is scrolled, kept from one editor's bar to the next (EP207).
    let scroll: NotebookTabBarScroll
}

struct EditorScreen: View {
    let documentID: UUID
    @ObservedObject var library: LibraryController
    @ObservedObject var presentation: PresentationState
    /// The open tabs, with the tab bar above the header; nil where there are none (EP119).
    let tabs: EditorTabs?
    /// Shows or hides the library sidebar beside the worksheet; nil where there is no sidebar.
    let toggleSidebar: (() -> Void)?
    /// True when the worksheet was opened from a library card: the page zooms in (EP87).
    let animatesEntrance: Bool
    /// Back, when the library runs the close transition itself; it gets the page area in window coordinates. Nil pops.
    let onClose: ((CGRect) -> Void)?

    /// `chrome` and `search` are injectable so a test can open the Pages and Search popovers the way a tap does, and
    /// `tools` so it can keep its tool settings (the tool row's edge among them) apart from the app's own.
    @MainActor
    init(documentID: UUID, library: LibraryController, presentation: PresentationState,
         chrome: PageChromeState? = nil, search: WorksheetSearchModel? = nil, tools: ToolState? = nil,
         tabs: EditorTabs? = nil, toggleSidebar: (() -> Void)? = nil,
         animatesEntrance: Bool = false, onClose: ((CGRect) -> Void)? = nil) {
        self.documentID = documentID
        self.library = library
        self.presentation = presentation
        self.tabs = tabs
        self.toggleSidebar = toggleSidebar
        self.animatesEntrance = animatesEntrance
        self.onClose = onClose
        _pageEntered = State(initialValue: !animatesEntrance)
        _chrome = StateObject(wrappedValue: chrome ?? PageChromeState())
        _search = StateObject(wrappedValue: search ?? WorksheetSearchModel())
        _tools = State(initialValue: tools ?? ToolState())
        _flip = StateObject(wrappedValue: CopyFlip(presentation: presentation))
    }
    /// The worksheet's Student copy and its renderer. EP177: the paired Teacher copy is `flip`'s.
    @State private var session: DocumentSession?
    @State private var renderer: (any CopyFlipRenderer)?
    @State private var errorMessage: String?
    @StateObject private var focusMode = WorksheetFocusMode()
    @StateObject private var chrome: PageChromeState
    /// The header's in-document search (EP63).
    @StateObject private var search: WorksheetSearchModel
    @StateObject private var pageThumbnails = PageThumbnailStore()
    @State private var tools: ToolState
    /// EP177: the Student copy and its paired Teacher copy, one over the other, and which one the canvas shows.
    @StateObject private var flip: CopyFlip
    /// EP186: the slide-over holding the copy the canvas is not showing; closed on every open and every swap.
    @State private var slideOver = SlideOverState()
    /// The paired Teacher copy's library id once this editor has opened it, so closing the editor closes it too.
    @State private var teacherCopyID: UUID?
    @StateObject private var flattenedExport = FlattenedExportModel()
    /// The remembered Add Page choice (EP61).
    @State private var addPageChoice = AddPageChoice.load()
    /// True while a page edit saves and the worksheet reopens on its new pages.
    @State private var editingPages = false
    /// EP245: how the library knows this editor, by the worksheet it can update in it.
    @State private var updateTokens: [UUID: UUID] = [:]
    /// What is typed into Go to Page (EP62).
    @State private var goToPageText = ""
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// False until the page has zoomed in on an animated open (EP87; see `DocumentTransition`). The page starts once
    /// it is there to zoom, or just appears if it is slow, as GoodNotes' does.
    @State private var pageEntered: Bool
    /// When the editor appeared, so a page that loads later zooms over what is left of the entrance; 0 until then.
    @State private var entranceStartedAt: CFTimeInterval = 0
    /// The page area in window coordinates, for the close transition.
    @State private var pageAreaFrame: CGRect = .zero
    /// The tool palette while a finger carries it (EP102). Only the palette reads it, so a move of the finger never
    /// rebuilds the editor.
    @State private var toolbarCarry = ToolbarCarry()
    /// EP169: the tool row's frame in the page area, which the Pencil palette's button keeps off.
    @State private var toolRowFrame: CGRect?
    /// True while the worksheet lands its ink to leave for another tab (EP119).
    @State private var leavingForTab = false

    private var entrance: DocumentTransition.Entrance {
        DocumentTransition.entrance(pageEntered: pageEntered, reduceMotion: reduceMotion)
    }

    /// Whether the page area has its content (the page, or why it cannot show), so the zoom has something to grow.
    private var pageContentReady: Bool { renderer != nil || errorMessage != nil }

    /// Starts the page's zoom. A hosted page that arrives after the zoom started would land settled, so the zoom waits
    /// for it, but still ends when it would have; a page too slow for that just appears when it is ready.
    private func enterPage() {
        guard !pageEntered else { return }
        let elapsed = CACurrentMediaTime() - entranceStartedAt
        if let animation = DocumentTransition.pageAnimation(elapsed: elapsed, reduceMotion: reduceMotion) {
            withAnimation(animation) { pageEntered = true }
        } else {
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) { pageEntered = true }
        }
    }

    /// Back: the library's close transition when it runs one, else a plain pop.
    private func close() {
        if let onClose { onClose(pageAreaFrame) } else { dismiss() }
    }

    /// A tap on another tab (EP119).
    private func selectTab(_ id: UUID) {
        guard let tabs, id != documentID else { return }
        leaveForTab { tabs.select(id) }
    }

    /// A tab's close button (EP119). Only closing the tab in front leaves this worksheet.
    private func closeTab(_ id: UUID) {
        guard let tabs else { return }
        if id == documentID { leaveForTab { tabs.close(id, pageAreaFrame) } } else { _ = tabs.close(id, pageAreaFrame) }
    }

    /// Leaves the worksheet for another tab (EP119): lands every stroke and ink change still in flight and remembers
    /// where it was left (EP121's reading position), then runs `leave`. Input stays off from then on; if `leave` did
    /// not go anywhere, it comes back on.
    private func leaveForTab(_ leave: @escaping () -> Bool) {
        guard !leavingForTab, !editingPages else { return }
        leavingForTab = true
        Task {
            for copy in flip.renderers { await copy.landInkBeforeLeaving(timeout: NotebookLeave.inkWait) }
            if !leave() {
                leavingForTab = false
                for copy in flip.renderers { copy.setPageInput(true) }
            }
        }
    }

    private var pillState: SharePillState {
        SharePillState.current(otherDisplayAttached: presentation.otherDisplayAttached,
                               externalSceneCount: presentation.externalSceneCount,
                               mainSceneActive: presentation.mainSceneActive)
    }

    /// iPad landscape keeps the full sharing copy; portrait and iPhone shorten it.
    private var shortPill: Bool { !(horizontalSizeClass == .regular && verticalSizeClass == .compact) }

    /// EP177: the copy the canvas shows: the Student copy, or the Teacher copy the teacher flipped it to.
    private var shownSession: DocumentSession? { flip.shown == .teacher ? flip.teacherSession ?? session : session }
    private var shownRenderer: (any CopyFlipRenderer)? { flip.shownRenderer ?? renderer }

    /// EP189: the open worksheet's folder, for Ready to teach's Teacher copies check.
    private var readyToTeachCopies: ReadyToTeach.TeacherCopies {
        guard let record = session?.record ?? library.documents.first(where: { $0.id == documentID }) else {
            return ReadyToTeach.TeacherCopies(folder: "", total: 0, missing: [])
        }
        return ReadyToTeach.teacherCopies(beside: record, in: library.documents)
    }

    /// Thumbnails show page content, so they follow the same main-screen policy as the pages themselves.
    private var pagesAvailable: Bool {
        guard let shownSession, renderer != nil, shownSession.pdf.pageCount > 0 else { return false }
        return presentation.policy.rendersOnMainScreen(shownSession.record)
    }

    /// EP177: the Teacher copy may not be drawn on the main screen now (`PresentationPolicy`): its pages leave the view
    /// hierarchy, and while the canvas is flipped to it the placeholder stands in its place.
    private var teacherCopyHidden: Bool {
        flip.teacherSession.map { !presentation.policy.rendersOnMainScreen($0.record) } ?? false
    }

    private func pageNavigator(_ session: DocumentSession) -> some View {
        PageNavigatorView(session: session, thumbnails: pageThumbnails, currentPage: chrome.currentPage,
                          onSelect: { index in chrome.selectPage(index) },
                          onAction: canAddPages ? { action in pageAction(action) } : nil)
    }

    /// Only a Student copy takes added pages; a Teacher copy stays exactly as delivered, so page tools are off while the
    /// canvas is flipped to it (EP177). Read-only mode takes no page tools at all (EP63).
    private var canAddPages: Bool {
        flip.shown == .student && session?.record.role == .student && pagesAvailable && !editingPages && !chrome.readOnly
    }

    /// EP177: Clear Page and Clear All Ink, on whichever copy the canvas shows: the Teacher copy takes ink like any page.
    private var canEditInk: Bool { shownSession != nil && pagesAvailable && !editingPages && !chrome.readOnly }

    /// Read-only (EP63) hides the tool row, as GoodNotes does.
    private var showsTools: Bool { !chrome.readOnly }

    /// The edge the tool palette floats against (EP100).
    private var dock: ToolbarDock { tools.settings.toolbarDock }

    var body: some View {
        VStack(spacing: 0) {
            // EP119: GoodNotes' tab bar, just under the status bar, above the worksheet's own bar.
            VStack(spacing: 0) {
                if !focusMode.active, let tabs {
                    NotebookTabBar(tabs: tabs.bar(), active: documentID, scroll: tabs.scroll,
                                   onSelect: { id in selectTab(id) }, onClose: { id in closeTab(id) })
                        .disabled(leavingForTab || editingPages)
                }
                if !focusMode.active { header }
                if let session { InkSaveBanner(session: session) }
                if let teacher = flip.teacherSession { InkSaveBanner(session: teacher) }
            }
            // EP169: a touch on the header while the tool palette is open only closes it.
            .overlay { if showsTools && tools.paletteOpen { PencilPaletteDismissShield { tools.closePalette() } } }
            // EP101: the tool palette floats over the page (see `pageArea`), so the page keeps the whole worksheet.
            pageArea
        }
        // `canvas`, as behind the pages (design 5.2), down through the strip under the home indicator, which showed the
        // system's white (black in dark mode).
        .background(Theme.canvas.ignoresSafeArea(edges: .bottom))
        // Not in onAppear: that runs inside the library's no-animation push, which would settle the page at once.
        .task {
            guard !pageEntered else { return }
            entranceStartedAt = CACurrentMediaTime()
            if pageContentReady { enterPage(); return }
            // A page still loading when the entrance would have ended shows its progress as it always did.
            try? await Task.sleep(for: .seconds(reduceMotion ? DocumentTransition.reduceMotionDuration
                                                           : DocumentTransition.openPageEntrance))
            enterPage()
        }
        .onChange(of: pageContentReady) { _, ready in if ready, entranceStartedAt > 0 { enterPage() } }
        // The worksheet header replaces the system nav bar (EP54, laid out like GoodNotes).
        .toolbar(.hidden, for: .navigationBar)
        .preference(key: WorksheetFocusPreference.self, value: focusMode.active)
        .ignoresSafeArea(.container, edges: focusMode.active ? .top : [])
        .flattenedExportSheet(flattenedExport)
        .onChange(of: addPageChoice) { _, choice in choice.save() }
        .onChange(of: chrome.readOnly) { _, readOnly in
            if readOnly {
                if focusMode.active { focusMode.toggle() }
                tools.settingsTool = nil
                tools.closePalette()
            }
            for copy in flip.renderers { copy.setReadOnly(readOnly) }
        }
        // Matches show page text, so search follows the main-screen policy like the pages and thumbnails.
        .onChange(of: pagesAvailable) { _, available in if !available { search.close() } }
        .onChange(of: teacherCopyHidden, initial: true) { _, hidden in flip.setTeacherHidden(hidden) }
        .alert("Go to Page", isPresented: $chrome.goToPageOpen) {
            let count = shownSession?.pdf.pageCount ?? 0
            TextField(PageNumberField.range(pageCount: count), text: $goToPageText)
                .keyboardType(.numberPad)
            Button("Go") {
                if let index = PageNumberField.index(from: goToPageText, pageCount: count) { chrome.jumpToPage?(index) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Page \(PageNumberField.range(pageCount: shownSession?.pdf.pageCount ?? 0))")
        }
        .alert(ClearPageText.title(chrome.pageToClear ?? 0),
               isPresented: Binding(get: { chrome.pageToClear != nil }, set: { if !$0 { chrome.pageToClear = nil } }),
               presenting: chrome.pageToClear) { page in
            Button("Clear Page", role: .destructive) { shownRenderer?.clearInk(onPage: page) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(ClearPageText.message)
        }
        .alert(DeletePage.title(chrome.pageToDelete?.index ?? 0),
               isPresented: Binding(get: { chrome.pageToDelete != nil }, set: { if !$0 { chrome.pageToDelete = nil } }),
               presenting: chrome.pageToDelete) { target in
            Button(DeletePage.confirm, role: .destructive) { deletePage(target) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(DeletePage.message)
        }
        .alert(ClearAllInkText.title, isPresented: $chrome.clearAllInkOpen) {
            Button(ClearAllInkText.confirm, role: .destructive) { shownRenderer?.clearAllInk(undoManager: nil) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(ClearAllInkText.message)
        }
        .task {
            do {
                let opened = try await library.open(documentID)
                presentation.student.opened(opened.record)
                LastWorksheet().opened(opened.record)
                install(opened, startPage: nil)
                takeUpdates(of: .student, documentID)
                // EP177: the paired Teacher copy opens too, under the worksheet, so the Teacher button turns the page
                // over to it at once. It stays in the main scene, like every Teacher copy.
                guard let teacherCopy = await library.teacherCopy(for: opened.record), !Task.isCancelled else {
                    lessonWorksheetOpened(opened.record, teacherID: nil)
                    return
                }
                let teacher = try? await library.open(teacherCopy.record.id)
                if teacher != nil { teacherCopyID = teacherCopy.record.id }
                guard !Task.isCancelled else { return }
                guard let teacher else { return lessonWorksheetOpened(opened.record, teacherID: nil) }
                installTeacher(teacher)
                takeUpdates(of: .teacher, teacher.record.id)
                lessonWorksheetOpened(opened.record, teacherID: teacher.record.id)
                await matchCopies()
            } catch { errorMessage = error.localizedDescription }
        }
        .onDisappear {
            LastWorksheet().closed(documentID)
            chrome.cancel()
            search.close()
            tools.cancelToast()
            tools.settingsTool = nil
            tools.closePalette()
            presentation.student.clear()
            presentation.lessonInk.worksheetClosed(documentID)
            session?.drawingDidChange = nil
            flip.teacherSession?.drawingDidChange = nil
            // EP160: the page tools' actions and the renderer's Teach and page undo capture this view, whose state holds
            // the renderer, the session and `chrome`; left set, they keep the whole worksheet in memory after it closes.
            chrome.detachEditor()
            flip.detach()
            renderer?.onTeach = nil
            renderer?.pageUndo = nil
            for (id, token) in updateTokens { library.editorClosed(id, token: token) }
            updateTokens = [:]
            let teacherID = teacherCopyID
            Task {
                do {
                    try await library.close(documentID)
                    if let teacherID { try await library.close(teacherID) }
                } catch { library.errorMessage = error.localizedDescription }
            }
        }
    }
}

extension EditorScreen {
    /// The page with what floats over it: the page pill and the tool toast.
    private var pageArea: some View {
            ZStack(alignment: .topLeading) {
                Group {
                    if renderer != nil, session != nil {
                        // EP177: both copies, one over the other. A page edit puts a new Student renderer in the same
                        // container.
                        CopyFlipHost(controller: flip.controller)
                            .overlay {
                                if flip.shown == .teacher, teacherCopyHidden {
                                    // The Teacher copy's pages leave the view hierarchy, so a captured main screen gets
                                    // no pixels.
                                    PrivatePlaceholder(text: "Teacher copy · private. Hidden while another screen shows this iPad, or while inactive.")
                                }
                            }
                    } else if let errorMessage { ContentUnavailableView("Unable to open worksheet", systemImage: "exclamationmark.triangle", description: Text(errorMessage)) }
                    else { ProgressView("Opening worksheet") }
                }
                // EP87: the page grows from the centre while it fades in. Only a transform and an opacity change, and
                // only on the way in; settled, both are identity.
                .scaleEffect(entrance.pageScale)
                .opacity(entrance.pageOpacity)
                if chrome.pagePillVisible, let session = shownSession, session.pdf.pageCount > 0 {
                    PagePill(current: chrome.currentPage, total: session.pdf.pageCount,
                             showsPages: chrome.isShowingPages(from: .pill)) {
                        pageNavigator(session)
                    }
                    .disabled(!pagesAvailable)
                    // Above a palette floating along the bottom (EP101).
                    .padding(.bottom, showsTools && dock == .bottom ? ToolbarDockDrag.margin + ToolbarStrip.height : 0)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }
                // EP101: the tool palette floats over the page against its edge, where it was left. EP186: the
                // slide-over slides over it, and its pull tab is never under it.
                if showsTools {
                    ToolbarFloatLayout(dock: dock, along: tools.settings.toolbarAlong,
                                       tabSide: flip.hasTeacherCopy ? slideOver.side : nil) { toolRow }
                        .transition(.opacity)
                        // Carried, it passes over the pull tab rather than under it.
                        .zIndex(toolbarCarry.isCarrying ? 1 : 0)
                    // EP169: the Pencil tool palette's button floats over the page, under the slide-over.
                    // EP175: only while Pencil double-tap is set to the tool palette.
                    if tools.showsPaletteButton {
                        PencilPaletteButtonLayer(tools: tools, toolbar: toolRowFrame, dock: dock)
                    }
                }
                // EP186: the copy the canvas is not showing, at the side, closed until its pull tab is tapped. Main
                // scene only: the class sees the canvas, never this.
                if flip.hasTeacherCopy, let aside = flip.asideSession {
                    CopySlideOverOverlay(copy: flip.shown.other, session: aside,
                                         content: .resolve(aside.record, policy: presentation.policy,
                                                           mainSceneActive: presentation.mainSceneActive),
                                         state: slideOver,
                                         landedPage: { [weak flip] in flip?.asidePage },
                                         isEnabled: !editingPages && !leavingForTab)
                }
                // EP169: the open palette, over everything on the page, with the cover that closes it.
                if showsTools { PencilPaletteBarLayer(tools: tools, toolbar: toolRowFrame, dock: dock) }
            }
            .coordinateSpace(.named(PencilPaletteGeometry.space))
            .animation(.easeOut(duration: 0.15), value: tools.paletteOpen)
            .overlay(alignment: dock == .bottom ? .bottom : .top) {
            ToolToastOverlay(toast: tools.toast, fromBottom: dock == .bottom)
        }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { pageAreaFrame = $0 }
    }

    private func toggleFocusMode() {
        guard !editingPages, !leavingForTab else { return }
        tools.settingsTool = nil
        tools.closePalette()
        chrome.closePages()
        search.close()
        focusMode.toggle()
    }

    /// The tool palette, which a finger carries (EP102).
    private var toolRow: some View {
        ToolbarStrip(tools: tools, dock: dock, onDrag: { phase in dragToolRow(phase) },
                     onMove: { target in moveToolRow(to: target) },
                     focusControls: focusMode.active ? FocusPaletteControls(
                        shown: flip.shown, hasTeacher: flip.hasTeacherCopy, enabled: !editingPages && !leavingForTab,
                        flip: { flipCopy() }, undo: { shownRenderer?.undo() }, redo: { shownRenderer?.redo() },
                        exit: { toggleFocusMode() }) : nil)
            // Where it lies, for the palette button to keep off it (EP169). While a finger carries it the button stays
            // put: nothing on the page moves or shows where the palette will land (EP104).
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PencilPaletteGeometry.space)) } action: { frame in
                if !toolbarCarry.isCarrying { toolRowFrame = frame }
            }
            .modifier(ToolbarCarried(carry: toolbarCarry))
    }

    /// EP100, EP101, EP102, EP104: a finger that touches the palette and drags carries it, with no hold, the tool it
    /// landed on staying under the finger. While it is carried nothing shows where it will land (EP104): no band, no
    /// outline, no tick as it nears an edge; it just goes where the finger takes it. When it is let go it snaps against
    /// the edge nearest the finger, where it was let go along it, and stays there across worksheets and launches.
    private func dragToolRow(_ phase: ToolbarDragRecognizer.Phase) {
        let carry = toolbarCarry
        switch phase {
        case .began(let start, let point, let palette):
            tools.settingsTool = nil
            tools.closePalette()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            carry.pickUp(at: start, palette: palette, finger: point)
            withAnimation(.easeOut(duration: 0.15)) { carry.isCarrying = true }
        case .moved(let point):
            guard carry.isCarrying else { return }
            // No animation: the palette is exactly where the finger is, every frame.
            carry.follow(point)
        case .ended(let point, let velocity):
            guard carry.isCarrying else { return }
            carry.follow(point)
            let landing = ToolbarDockDrag.landing(from: carry.start, palette: carry.palette, dock: dock, to: point,
                                                  velocity: velocity, in: pageAreaFrame)
            moveToolRow(to: landing.dock, along: landing.along)
        case .cancelled:
            guard carry.isCarrying else { return }
            withAnimation(ToolbarDockDrag.snapAnimation(reduceMotion: reduceMotion)) { putDown() }
        }
    }

    /// Puts the palette against `target`'s edge, `along` it (where it already was along an edge when nil), with the
    /// snap. A carried palette flies on from where the finger let it go to where it lands, turning as it goes.
    private func moveToolRow(to target: ToolbarDock, along: Double? = nil) {
        tools.settingsTool = nil
        let along = along ?? tools.settings.toolbarAlong
        if toolbarCarry.isCarrying { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        withAnimation(ToolbarDockDrag.snapAnimation(reduceMotion: reduceMotion)) {
            tools.setToolbarPosition(target, along: along)
            putDown()
        }
    }

    /// The finger has let the palette go: it lies where its edge and place put it.
    private func putDown() {
        toolbarCarry.translation = .zero
        toolbarCarry.isCarrying = false
    }
}

extension EditorScreen {
    private func install(_ opened: DocumentSession, startPage: Int?) {
        session = opened
        pageThumbnails.reset()
        let made = PageRendererFactory.make(session: opened, student: presentation.student, tools: tools, focusMode: focusMode)
        made.startPage = startPage
        made.readingPositions = ReadingPositions()
        flip.onShownPageChange = { [weak chrome] page in chrome?.notePageChange(page) }
        flip.onFlip = { copy in flipped(to: copy) }
        chrome.jumpToPage = { [weak flip] page in flip?.shownRenderer?.goToPage(page) }
        chrome.addPage = { template in addPage(template) }
        chrome.toggleBookmark = { toggleBookmark(chrome.currentPage) }
        chrome.rotatePage = { clockwise in rotatePage(clockwise: clockwise) }
        chrome.changeTemplate = { template in changeTemplate(template) }
        chrome.pageAction = { action in pageAction(action) }
        // EP153: only a Student copy takes added pages, so only it offers Teach.
        if opened.record.role == .student { made.onTeach = { request in teach(request) } }
        made.setReadOnly(chrome.readOnly)
        search.highlight = { [weak flip] matches, current in flip?.shownRenderer?.highlightSearch(matches, current: current) }
        search.reveal = { [weak flip] match in flip?.shownRenderer?.reveal(match) }
        renderer = made
        flip.installStudent(opened, renderer: made)
        // A page edit reopens the worksheet on a new PDF: an open search runs again on its pages.
        search.attach(opened.pdf)
    }

    /// EP177: the paired Teacher copy, open under the worksheet. It takes ink like any page, but no page edit or Teach.
    private func installTeacher(_ teacher: DocumentSession) {
        let made = PageRendererFactory.make(session: teacher, student: presentation.student, tools: tools, focusMode: focusMode)
        made.readingPositions = ReadingPositions()
        made.setReadOnly(chrome.readOnly)
        flip.installTeacher(teacher, renderer: made, match: nil)
        flip.setTeacherHidden(teacherCopyHidden)
    }

    /// EP158: which Teacher page answers each worksheet page, by their words, read off the main thread once per pair of
    /// files and kept.
    private func matchCopies() async {
        guard let student = flip.studentSession, let teacher = flip.teacherSession else { return }
        let match = await TeacherCopyPageMatches.shared.match(
            student: student.originalURL, studentHash: student.record.source.sha256.rawValue,
            teacher: teacher.originalURL, teacherHash: teacher.record.source.sha256.rawValue)
        // An update may have put another file in since (EP245), and it has its own match.
        guard !Task.isCancelled, flip.studentSession?.record.source.sha256 == student.record.source.sha256,
              flip.teacherSession?.record.source.sha256 == teacher.record.source.sha256 else { return }
        flip.matchFound(match)
    }

    /// EP245: from now on the library may update this copy while it is open here (`LibraryController.replace`).
    private func takeUpdates(of copy: ClassCopy, _ id: UUID) {
        let editor = OpenWorksheetEditor(
            isReady: { !editingPages && !leavingForTab && flip.renderers.allSatisfy(\.isInkSettled) },
            stopInk: {
                editingPages = true
                for copy in flip.renderers { await copy.landInkBeforeLeaving(timeout: NotebookLeave.inkWait) }
            },
            savesInkAsShown: { (copy == .student ? flip.studentRenderer : flip.teacherRenderer)?.savesInkAsShown ?? false },
            resumeInk: {
                editingPages = false
                for copy in flip.renderers { copy.setPageInput(true) }
            },
            show: { next, change in showUpdate(next, of: copy, after: change) })
        updateTokens[id] = editor.token
        library.editorOpened(id, editor)
    }

    /// EP245: the updated worksheet takes the place of the old one on the canvas, on the same page if it still has it.
    /// `next` is nil when it could not be opened: the old pages then stay, taking no ink.
    private func showUpdate(_ next: DocumentSession?, of copy: ClassCopy, after change: WorksheetChange) {
        defer { editingPages = false }
        guard let next else { return }
        // The update is shown on the worksheet itself, whichever copy the canvas was turned to.
        slideOver.close()
        if flip.shown == .teacher { flip.flip() }
        let hadInk = (copy == .student ? flip.studentSession : flip.teacherSession)?.hasAnyInk == true
        (copy == .student ? flip.studentRenderer : flip.teacherRenderer)?.retire()
        switch copy {
        case .student:
            let page = min(chrome.currentPage, next.pdf.pageCount - 1)
            presentation.student.opened(next.record)
            install(next, startPage: max(page, 0))
            flip.teacherRenderer?.setPageInput(true)
        case .teacher:
            installTeacher(next)
            flip.studentRenderer?.setPageInput(true)
        }
        switch change {
        case .update:
            tools.showToast(symbol: "arrow.triangle.2.circlepath",
                            text: hadInk ? "Worksheet updated. Its ink is saved on your Mac." : "Worksheet updated.")
        case .inkCleared:
            tools.showToast(symbol: "checkmark.circle", text: "Old ink cleared for the next lesson. It is saved on your Mac.")
        }
        Task { await matchCopies() }
    }

    /// EP177: the Teacher button. The canvas turns to the other copy, landing on the same question.
    private func flipCopy() {
        guard flip.hasTeacherCopy, !editingPages, !leavingForTab else { return }
        tools.settingsTool = nil
        tools.closePalette()
        chrome.closePages()
        flip.flip()
    }

    /// EP177: the canvas now shows `copy`: search, thumbnails and the page pill follow it.
    private func flipped(to copy: ClassCopy) {
        // EP186: the two copies trade places; the one that left the canvas waits in the slide-over, closed.
        slideOver.close()
        pageThumbnails.reset()
        search.highlight?([], nil)
        if let shownSession { search.attach(shownSession.pdf) }
    }

    /// EP177: tells the lesson's "Clear ink?" which worksheet is open, and how to clear its copies while it is.
    private func lessonWorksheetOpened(_ record: DocumentRecord, teacherID: UUID?) {
        presentation.lessonInk.worksheetOpened(.init(studentID: record.id, title: record.title, teacherID: teacherID)) { [weak flip] copy in
            guard let flip else { return }
            (copy == .student ? flip.studentRenderer : flip.teacherRenderer)?.clearInkForLessonEnd()
        }
    }

    /// The page in view's entry in the manifest.
    private var currentEntry: PageEntry? { session?.page(at: chrome.currentPage) }

    /// Bookmarks page `index`, or removes its bookmark. The worksheet stays as it is (EP62).
    private func toggleBookmark(_ index: Int) {
        guard canAddPages, let page = session?.page(at: index) else { return }
        Task { await library.setBookmark(!page.isBookmarked, pageID: page.id, in: documentID) }
    }

    /// Turns the page in view a quarter turn, its ink with it (EP62).
    private func rotatePage(clockwise: Bool) {
        guard canAddPages, let page = currentEntry else { return }
        editPages(.rotate(page.id, clockwise: clockwise), show: chrome.currentPage)
    }

    /// Draws the page in view, an added paper page, on `template` instead (EP62).
    private func changeTemplate(_ template: PaperTemplate) {
        chrome.changeTemplateOpen = false
        guard canAddPages, let page = currentEntry, let current = page.template, current != template else { return }
        editPages(.changeTemplate(page.id, template), show: chrome.currentPage)
    }

    /// EP192: deletes the page More › Delete Page asked about, once the teacher confirms, if it is still that page.
    /// The page that takes its place, or the one before it when it was the last, is then in view.
    private func deletePage(_ target: DeletePage.Target) {
        guard canAddPages, let session, let page = session.page(at: target.index), page.id == target.id,
              DeletePage.allowed(page, pageCount: session.pdf.pageCount) else { return }
        editPages(.remove(page.id), show: target.index)
    }

    /// Saves the page in view's ink, changes the pages, then reopens the worksheet on its new pages with `show` in
    /// view, and then runs `done` with them. Ink input is off throughout, so no stroke lands on a page that is moving.
    /// Returns false, doing nothing, while another page edit is under way.
    @discardableResult
    private func editPages(_ edit: LibraryController.PageEdit, show page: Int,
                           done: ((DocumentSession, any WorksheetPageRenderer) -> Void)? = nil) -> Bool {
        guard let old = renderer, session != nil, !editingPages else { return false }
        editingPages = true
        old.setPageInput(false)
        Task {
            defer { editingPages = false }
            do {
                let next = try await library.editPages(documentID, edit)
                old.retire()
                install(next, startPage: min(max(page, 0), next.pdf.pageCount - 1))
                if let made = renderer { done?(next, made) }
            } catch {
                if library.liveSession(for: documentID) != nil { old.setPageInput(true) }
            }
        }
        return true
    }

    /// EP153: the lasso's Teach. Adds the Teach page straight after the page the lasso was drawn on, turns to it with
    /// the pen in hand, and makes removing it the first undo. The page the lasso was on is left as it was. EP196: Teach
    /// (Recording) does the same with its Recording Pages page, landing with the question at the recording column's top.
    private func teach(_ request: TeachRequest) {
        guard canAddPages else { return }
        if request.recording, focusMode.active {
            focusMode.toggle()
            guard !focusMode.active else { return }
        }
        editPages(.teach(request), show: request.index) { next, made in
            guard let added = next.page(at: request.index)?.id else { return }
            if tools.current == .lasso { tools.select(.pen) }
            if request.recording {
                made.startPageInRecordingColumn = true
            } else {
                // The question is at the page's top, which would land under the palette at the top of the view.
                made.startPageLeadIn = TeachPage.landingLeadIn
            }
            made.pageUndo = PageUndo(name: "Teach", page: request.index) {
                editPages(.remove(added), show: request.sourcePage)
            }
        }
    }

    /// Adds a page of `template` at the remembered position relative to the page in view.
    private func addPage(_ template: PaperTemplate) {
        guard let session else { return }
        chrome.addPageOpen = false
        addPageChoice.used(template)
        let index = addPageChoice.position.index(current: chrome.currentPage, count: session.pdf.pageCount)
        editPages(.insert(template, at: index), show: index)
    }

    private func pageAction(_ action: PageNavigatorAction) {
        guard let session else { return }
        let template = addPageChoice.current
        switch action {
        case .addBefore(let index): editPages(.insert(template, at: index), show: index)
        case .addAfter(let index): editPages(.insert(template, at: index + 1), show: index + 1)
        case .addLast: editPages(.insert(template, at: session.pdf.pageCount), show: session.pdf.pageCount)
        case .duplicate(let index):
            guard let page = session.page(at: index) else { return }
            editPages(.duplicate(page.id), show: index + 1)
        case .delete(let index):
            guard let page = session.page(at: index), DeletePage.allowed(page, pageCount: session.pdf.pageCount) else { return }
            editPages(.remove(page.id), show: index)
        case .toggleBookmark(let index):
            toggleBookmark(index)
        case .move(let index, let target):
            guard let page = session.page(at: index), (0..<session.pdf.pageCount).contains(target), target != index else { return }
            editPages(.move(page.id, to: target), show: target)
        }
    }

    /// The Ember title bar (EP54 layout, EP57 colours): back, library sidebar, pages, search and export on the
    /// left; the title with its menu in the centre; undo, redo, the Teacher copy flip (EP177, only for a worksheet with
    /// one), bookmark, Add Page, read-only, while presenting Freeze (EP152), the student view and More on the right.
    /// Read-only greys the bar and drops undo and redo (EP63).
    private var header: some View {
        HeaderBarLayout {
            HStack(spacing: WorksheetHeaderMetrics.iconSpacing) { leadingActions }
            titleMenu
            HStack(spacing: WorksheetHeaderMetrics.iconSpacing) { trailingActions }
        }
        .padding(.horizontal, WorksheetHeaderMetrics.edgeInset)
        .frame(maxWidth: .infinity)
        .frame(height: WorksheetHeaderMetrics.barHeight)
        .background((chrome.readOnly ? Theme.headerBarReadOnly : Theme.headerBar).ignoresSafeArea(edges: .top))
        // With the tool row gone, the read-only bar keeps the row's hairline under it.
        .overlay(alignment: .bottom) {
            if chrome.readOnly { Rectangle().fill(Theme.line).frame(height: Theme.hairlineWidth) }
        }
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
    }

    @ViewBuilder
    private var leadingActions: some View {
        Button { close() } label: { HeaderIcon(symbol: "chevron.left") }
            .accessibilityLabel("Back")
        if let toggleSidebar {
            Button { withAnimation { toggleSidebar() } } label: { HeaderIcon(symbol: "sidebar.left") }
                .accessibilityLabel("Library sidebar")
        }
        Button { chrome.openPages(from: .toolbar) } label: { HeaderIcon(symbol: "square.grid.2x2") }
            .accessibilityLabel("Pages")
            .disabled(!pagesAvailable)
            .popover(isPresented: chrome.isShowingPages(from: .toolbar), arrowEdge: .top) {
                if let shownSession { pageNavigator(shownSession) }
            }
        if focusMode.available, !chrome.readOnly {
            Button { toggleFocusMode() } label: { HeaderIcon(symbol: "arrow.up.left.and.arrow.down.right") }
                .accessibilityLabel("Focus mode")
                .disabled(editingPages || leavingForTab)
        }
        // EP63: GoodNotes' Search, after the page grid.
        Button { search.isOpen = true } label: { HeaderIcon(symbol: "magnifyingglass") }
            .accessibilityLabel("Search")
            .disabled(!pagesAvailable)
            .popover(isPresented: $search.isOpen, arrowEdge: .top) {
                WorksheetSearchPopover(search: search)
            }
        Menu {
            exportRows
        } label: {
            HeaderIcon(symbol: "square.and.arrow.up")
        }
        .accessibilityLabel("Export")
        .disabled(session?.record.role != .student)
    }

    @ViewBuilder
    private var titleMenu: some View {
        if let session = shownSession {
            HeaderTitleMenu(session: session, currentPage: chrome.currentPage, pagesAvailable: pagesAvailable) {
                chrome.openPages(from: .toolbar)
            }
        } else {
            HeaderTitleLabel(title: "Worksheet")
        }
    }

    @ViewBuilder
    private var trailingActions: some View {
        // Read-only hides undo and redo, as GoodNotes does (EP63).
        if !chrome.readOnly {
            Button { shownRenderer?.undo() } label: { HeaderIcon(symbol: "arrow.uturn.backward") }
                .accessibilityLabel("Undo")
            Button { shownRenderer?.redo() } label: { HeaderIcon(symbol: "arrow.uturn.forward") }
                .accessibilityLabel("Redo")
        }
        // EP177: turns the page over to the Teacher copy and back, only on a worksheet that has one. EP186: labelled
        // Student and Teacher, so it is there to find whenever the worksheet has a pair, presenting or not, recording
        // or not; the copy the canvas is not showing waits in the slide-over at the side.
        if flip.hasTeacherCopy {
            Button { flipCopy() } label: {
                CopySwapLabel(shown: flip.shown)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(CopyFlipText.buttonIdentifier)
            .accessibilityLabel(CopyFlipText.buttonLabel(shown: flip.shown))
            .accessibilityValue(flip.shown.title)
            .accessibilityHint(CopyFlipText.buttonHint)
            .disabled(editingPages || leavingForTab)
        }
        // EP62: GoodNotes' bookmark, just before Add Page.
        if let session = shownSession {
            BookmarkHeaderButton(session: session, page: chrome.currentPage) { toggleBookmark(chrome.currentPage) }
                .disabled(!canAddPages)
        } else {
            HeaderIcon(symbol: "bookmark").disabled(true).accessibilityLabel("Bookmark page")
        }
        // EP61: GoodNotes' Add Page slot, after the Teacher copy book.
        Button { chrome.addPageOpen = true } label: { HeaderIcon(symbol: "doc.badge.plus") }
            .accessibilityLabel("Add Page")
            .disabled(!canAddPages)
            .popover(isPresented: $chrome.addPageOpen, arrowEdge: .top) {
                AddPagePopover(choice: $addPageChoice) { template in addPage(template) }
            }
        // EP63: GoodNotes' read-only toggle, after Add Page. Its icon says what a tap does: stop editing, or edit.
        Button { chrome.readOnly.toggle() } label: {
            HeaderIcon(symbol: chrome.readOnly ? "pencil.tip.crop.circle" : "pencil.slash")
        }
        .accessibilityLabel(chrome.readOnly ? "Edit" : "Read-only mode")
        .accessibilityHint(chrome.readOnly ? "Shows the tools so the pages take ink again" : "Hides the tools so the pages take no ink")
        // EP152: while presenting, freezes what the class sees, or unfreezes it, in one tap.
        ClassViewFreezeControl(presentation: presentation, present: presentation.present, freeze: presentation.student.freeze)
        Menu {
            WorksheetSharingRows(framing: $presentation.studentFraming)
            PresentOnMacRows(present: presentation.present)
            ReadyToTeachRow(isOpen: $chrome.readyToTeachOpen)
            ClassViewFreezeRows(presentation: presentation, present: presentation.present, freeze: presentation.student.freeze)
        } label: {
            HStack(spacing: 2) {
                if pillState.showsHeaderPill {
                    ClassCopyReader(indicator: presentation.student.classCopy) { classCopy in
                        SharePillLabel(state: pillState, short: shortPill, classCopy: classCopy)
                    }
                }
                // EP93: Present on Mac's light sits on the student-view icon, where the control is.
                HeaderIcon(symbol: "airplayvideo")
                    .overlay(alignment: .topTrailing) { PresentStatusDot(present: presentation.present).padding(6) }
            }
        }
        .accessibilityLabel("Sharing: \(pillState.accessibilityText)")
        .sheet(isPresented: $chrome.readyToTeachOpen) {
            ReadyToTeachSheet(present: presentation.present, teacherCopies: readyToTeachCopies)
        }
        Menu {
            if focusMode.available, !chrome.readOnly {
                Button("Focus mode", systemImage: "arrow.up.left.and.arrow.down.right") { toggleFocusMode() }
                    .disabled(editingPages || leavingForTab)
            }
            pageRows
            WorksheetSharingRows(framing: $presentation.studentFraming)
            PresentOnMacRows(present: presentation.present)
            ReadyToTeachRow(isOpen: $chrome.readyToTeachOpen)
            ClassViewFreezeRows(presentation: presentation, present: presentation.present, freeze: presentation.student.freeze)
            // EP209: the recording column over every worksheet, for a talk-over recorded on notes or a worksheet.
            RecordingOutlineRow(setting: .shared)
            HomeworkMarksRow(marks: library.homeworkMarks)
            exportRows
            NewInkRow()
        } label: {
            HeaderIcon(symbol: "ellipsis")
        }
        .accessibilityLabel("More options")
        .popover(isPresented: $chrome.changeTemplateOpen, arrowEdge: .top) {
            if let template = currentEntry?.template {
                NavigationStack {
                    PaperTemplatePicker(initial: template, title: "Change Template",
                                        fixedSize: currentEntry?.excerpt != nil) { changeTemplate($0) }
                }
                .frame(width: 380, height: 440)
                .tint(Theme.accent)
            }
        }
    }

    /// GoodNotes' page section at the top of More (EP62): the page in view's Rotate Page, Change Template (added
    /// paper only), Go to Page, Clear Page (EP120) and Delete Page (EP192, added pages only).
    @ViewBuilder
    private var pageRows: some View {
        Section("Page \(chrome.currentPage + 1)") {
            Menu {
                Button("Rotate Clockwise", systemImage: "rotate.right") { rotatePage(clockwise: true) }
                Button("Rotate Counterclockwise", systemImage: "rotate.left") { rotatePage(clockwise: false) }
            } label: {
                Label("Rotate Page", systemImage: "rotate.right")
            }
            .disabled(!canAddPages)
            Button("Change Template…", systemImage: "square.grid.3x3") {
                // Let the menu finish closing before the popover presents.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { chrome.changeTemplateOpen = true }
            }
            .disabled(!canAddPages || currentEntry?.template == nil)
            Button("Go to Page…", systemImage: "arrow.right.doc.on.clipboard") {
                goToPageText = ""
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { chrome.goToPageOpen = true }
            }
            .disabled(shownSession == nil || renderer == nil)
            // EP120: GoodNotes' Clear Page, in its place in More, after Go to Page.
            if let session = shownSession {
                ClearPageMenuButton(session: session, page: chrome.currentPage, enabled: canEditInk) {
                    chrome.pageToClear = chrome.currentPage
                }
            }
            // EP192: GoodNotes' Delete Page, last in the page section. Only a page added in Ember Slate can go.
            Button(DeletePage.row, systemImage: "trash", role: .destructive) {
                guard let page = currentEntry else { return }
                chrome.pageToDelete = DeletePage.Target(index: chrome.currentPage, id: page.id)
            }
            .disabled(!canAddPages || !DeletePage.allowed(currentEntry, pageCount: session?.pdf.pageCount ?? 0))
        }
        // EP159: beside Clear Page, the whole worksheet's reset to its original paper, in a section of its own as it
        // is not about the page in view.
        if let session = shownSession {
            Section {
                ClearAllInkMenuButton(session: session, enabled: canEditInk) { chrome.clearAllInkOpen = true }
            }
        }
    }

    /// Both exports ask, as they open, whether the pages go with the ink or without it (EP159).
    @ViewBuilder
    private var exportRows: some View {
        Menu {
            ExportInkChoiceRows { ink in flattenedExport.export(documentID, ink: ink, library: library) }
        } label: {
            HStack {
                Text("Export flattened PDF")
                Spacer()
                if flattenedExport.isExporting { ProgressView() }
            }
        }
        .disabled(session?.record.role != .student || flattenedExport.isExporting)
        Menu {
            ExportInkChoiceRows { ink in flattenedExport.export(documentID, page: chrome.currentPage, ink: ink, library: library) }
        } label: {
            Text("Export This Page")
        }
        .disabled(session?.record.role != .student || flattenedExport.isExporting)
    }
}

/// More › Clear All Ink for the whole worksheet (EP159). Off while no page holds ink, as there is nothing to clear, and
/// wherever the pages take no edits (read-only, a page edit saving), as Clear Page is. EP177: on the Teacher copy the
/// worksheet is flipped to, it clears the Teacher copy's ink.
private struct ClearAllInkMenuButton: View {
    @ObservedObject var session: DocumentSession
    let enabled: Bool
    let ask: () -> Void

    var body: some View {
        Button(ClearAllInkText.row, systemImage: "eraser.line.dashed", role: .destructive, action: ask)
            .disabled(!enabled || !session.hasAnyInk)
    }
}

/// The wording of Clear All Ink and its confirmation (EP159): a reset to the original paper, for reteaching.
enum ClearAllInkText {
    static let row = "Clear All Ink"
    static let title = "Clear all ink?"
    static let confirm = "Clear All Ink"
    static let message = "Every page of this worksheet goes back to its original paper: all writing, highlights and shapes "
        + "on every page are removed. Pages you added stay, cleared. You can undo it."
}

/// More › Clear Page for the page in view (EP120). Off while the page holds no ink, as there is nothing to clear, and
/// wherever the page takes no edits (read-only, a page edit saving).
private struct ClearPageMenuButton: View {
    @ObservedObject var session: DocumentSession
    let page: Int
    let enabled: Bool
    let ask: () -> Void

    var body: some View {
        Button("Clear Page", systemImage: "eraser", role: .destructive, action: ask)
            .disabled(!enabled || session.drawing(on: page).strokes.isEmpty)
    }
}

/// Delete Page (EP192), in More for the page in view and in a thumbnail's menu: which pages it can delete, and the
/// wording of its confirmation. Only a page added in Ember Slate goes, with its ink; the worksheet's own pages always
/// stay, so the last page is never deleted. A deleted page cannot be brought back, so it always asks first.
enum DeletePage {
    /// The page a confirmation is up for: its zero-based number then, and its id.
    struct Target: Equatable {
        let index: Int
        let id: String
    }

    static let row = "Delete Page"
    static let confirm = "Delete Page"
    static func title(_ page: Int) -> String { "Delete page \(page + 1)?" }
    static let message = "The page and everything on it are deleted. This cannot be undone."

    /// Whether `page`, of a worksheet of `pageCount` pages, can be deleted.
    static func allowed(_ page: PageEntry?, pageCount: Int) -> Bool {
        guard let page else { return false }
        return !page.isOriginal && pageCount > 1
    }
}

/// The wording of Clear Page's confirmation (EP120), shared by More and the eraser's options.
enum ClearPageText {
    static func title(_ page: Int) -> String { "Clear page \(page + 1)?" }
    static let eraserTitle = "Clear this page?"
    static let message = "All writing, highlights and shapes on this page are removed. The page and its PDF stay. You can undo it."
}

/// The header's bookmark for the page in view: an outline, filled once the page is bookmarked (EP62).
private struct BookmarkHeaderButton: View {
    @ObservedObject var session: DocumentSession
    let page: Int
    let toggle: () -> Void

    var body: some View {
        let isBookmarked = session.page(at: page)?.isBookmarked == true
        Button(action: toggle) { HeaderIcon(symbol: isBookmarked ? "bookmark.fill" : "bookmark") }
            .accessibilityLabel(isBookmarked ? "Remove bookmark" : "Bookmark page")
            .accessibilityAddTraits(isBookmarked ? .isSelected : [])
    }
}

/// The centred title and its menu, which holds the page count and save state that
/// used to sit under the title, and a way to every page.
private struct HeaderTitleMenu: View {
    @ObservedObject var session: DocumentSession
    let currentPage: Int
    let pagesAvailable: Bool
    let showPages: () -> Void

    private var saved: Bool { session.saveError == nil && !session.hasUnsavedInk }

    var body: some View {
        let page = WorksheetStatusText.page(currentPage, of: session.pdf.pageCount)
        let save = WorksheetStatusText.save(saved: saved)
        Menu {
            Section(session.record.title) {
                Label(page, systemImage: "doc")
                Label(save, systemImage: saved ? "checkmark.circle" : "clock")
            }
            Button("Show All Pages", systemImage: "square.grid.2x2") {
                // Let the menu finish closing before the popover presents.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: showPages)
            }
            .disabled(!pagesAvailable)
        } label: {
            HeaderTitleLabel(title: session.record.title)
        }
        .accessibilityLabel(session.record.title)
        .accessibilityValue("\(page), \(saved ? "saved" : "not saved")")
    }
}

private struct InkSaveBanner: View {
    @ObservedObject var session: DocumentSession
    var body: some View {
        if let error = session.saveError {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                Text("Ink has not saved: " + error + ". Your ink is still on screen.")
                    .lineLimit(2)
                Spacer()
                Button("Retry") { Task { try? await session.flush() } }
            }
            .font(Theme.meta)
            .foregroundStyle(Theme.warn)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.warnSoft)
        }
    }
}

/// The "2 / 3" pill shown while scrolling. Tapping it opens the page-thumbnail popover above it.
private struct PagePill<Pages: View>: View {
    let current: Int
    let total: Int
    @Binding var showsPages: Bool
    @ViewBuilder let pages: () -> Pages

    var body: some View {
        Button { showsPages = true } label: {
            Text("\(current + 1) / \(total)")
                .font(.system(.footnote, design: .default).weight(.semibold))
                .foregroundStyle(Theme.text)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(.thinMaterial, in: Capsule())
                .overlay(Capsule().stroke(Theme.line, lineWidth: Theme.hairlineWidth))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Page \(current + 1) of \(total)")
        .accessibilityHint("Shows every page")
        .popover(isPresented: $showsPages, arrowEdge: .bottom) { pages() }
        .padding(.bottom, 20)
    }
}

private struct PrivatePlaceholder: View {
    let text: String
    var body: some View {
        Text(text).padding().frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(uiColor: .systemBackground))
    }
}
