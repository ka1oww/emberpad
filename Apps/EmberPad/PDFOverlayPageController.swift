import UIKit
import PDFKit
import PencilKit
import EmberSyncKit

@MainActor
final class PDFOverlayPageController: UIViewController, WorksheetPageRenderer, @preconcurrency PDFPageOverlayViewProvider, PKCanvasViewDelegate, UIPencilInteractionDelegate, UIGestureRecognizerDelegate {
    let session: DocumentSession
    let student: StudentDisplayModel
    let tools: ToolState
    weak var focusMode: WorksheetFocusMode?
    /// EP209: More's TikTok outline, which shows the recording column over this worksheet too.
    let recordingOutline: RecordingOutlineSetting
    private var recordingOutlineObserver: NSObjectProtocol?
    private var homeworkMarksObserver: NSObjectProtocol?
    private let focusTap = UITapGestureRecognizer()
    private var focusAnchor: (page: PDFPage, point: CGPoint, screenY: CGFloat)?
    private var normalPageTop: CGFloat = 0
    private var normalScrollInset: CGFloat = 0
    private var normalSafeAreaTop: CGFloat = 0
    private var focusLayoutEntering = false
    /// Internal, not private, so the EP-15 external-display screenshot test can scroll and zoom it.
    let pdfView = PageHitTestPDFView()
    private(set) var canvases: [Int: PKCanvasView] = [:]
    /// Each live canvas's page view (EP-49), in the overlay PDFKit holds (EP164), held here as well as by PDFKit so a
    /// canvas always keeps its page space.
    private var pageViews: [Int: PageOverlayView] = [:]
    private weak var activeCanvas: PKCanvasView?
    /// EP151: a page a touch landed on, readied for the Pencil before UIKit says whether the touch is the Pencil.
    private weak var armedCanvas: PKCanvasView?
    private var pageObserver: NSObjectProtocol?
    private var viewportObservers: [NSObjectProtocol] = []
    private var scrollObservation: NSKeyValueObservation?
    /// Scroll and zoom republish the student viewport at 30 Hz at most.
    private lazy var viewportThrottle = MirrorThrottle { [weak self] in self?.publishPage() }
    /// EP-30: observes Pencil strokes beside PencilKit to draw them live on the student view. Internal for tests.
    let liveInk = LiveInkRecognizer()
    /// The page and style of the stroke `liveInk` is tracking, fixed at pen-down.
    private var liveStroke: (page: Int, style: LiveInkStyle)?
    /// EP56: the pen's strokes drawn on this iPad as they will look after lift, from pen-down until the page has
    /// drawn their committed ink. Internal for tests.
    private(set) var livePen = LivePenStrokes()
    /// The clock the live pen's timeouts run by. Internal so tests can move it.
    var livePenClock: () -> TimeInterval = { CACurrentMediaTime() }
    private var livePenExpiry: DispatchWorkItem?
    /// Pages whose live strokes are checked, once this turn is over, for strokes that have left the page (EP113).
    private var livePenLeftPageChecks: Set<Int> = []
    /// The names of the undo steps EmberPad makes for ink itself (EP113), none of which ever changes nothing.
    private var ownInkStepNames: Set<String> = [PendingInkEdit.inkActionName, PendingInkEdit.straightLineActionName,
                                                "Scribble to Erase", "Erase", "Clear Page"]
    /// P6: the laser pointer's Pencil input, on while the laser is chosen. Internal for tests.
    let laser = LaserPointerRecognizer()
    /// The laser dot on this iPad, above the pages. Internal for tests.
    let laserDot = PDFOverlayPageController.makeLaserDot()
    /// Trail mode's fading line on this iPad, under the dot, in this controller's view coordinates. Internal for tests.
    let laserTrailLayer = LaserTrailLayer()
    private var laserTrail = LaserTrail<Int>()
    /// The clock the trail fades by. Internal so tests can fade it without waiting.
    var laserClock: () -> TimeInterval = { CACurrentMediaTime() }
    private var laserTrailLink: CADisplayLink?
    /// EP68: the eraser's reach, a see-through circle under the Pencil while the eraser touches or hovers over a page.
    /// Internal for tests.
    let eraserCircle = EraserPreview.makeLayer()
    /// Watches the eraser's Pencil touches beside PencilKit's, as live ink does, to move the circle. Internal for tests.
    let eraserTouch = LiveInkRecognizer()
    /// Apple Pencil hover with the eraser chosen, on iPads that support it; elsewhere it never fires. Internal for tests.
    let eraserHover = UIHoverGestureRecognizer()
    /// EP99: the whole-stroke eraser is EmberPad's own, so while it is chosen this takes the Pencil on the worksheet,
    /// as the laser's does: PencilKit's drawing recogniser is off, and the Pencil must not scroll the pages instead.
    /// Fingers never reach it. Internal for tests.
    let wholeStrokeEraserClaim = LaserPointerRecognizer()
    /// The whole-stroke eraser stroke in progress, if any. Internal for tests.
    private(set) var wholeStrokeErase: WholeStrokeEraseStroke?
    /// How many drawings whole-stroke erases have given the pages (EP193). Internal for tests.
    private(set) var wholeStrokeEraseDrawingCount = 0
    /// EP216: an erase that has ended while the page could not be given its drawing (PencilKit held a stroke): its
    /// patches stand until the page is given it.
    private var unlandedErase: WholeStrokeEraseStroke?
    /// The page ink space of the eraser stroke in progress, fixed at pen-down.
    private weak var eraserStrokeSpace: UIView?
    /// EP120: a confirmed Clear Page waiting for PencilKit to commit a stroke it still holds. Internal for tests.
    var pendingClearPage: DispatchWorkItem?
    private var currentPage = 0
    /// EP151: a page change the teacher's own scroll made, whose focus, page pill and saved reading position wait for
    /// the scroll to stop. Focusing a page mid-scroll cost a frame or more each time a page boundary went by.
    private var pageSettlePending = false
    /// The page the scroll landed on is focused when it stops, unless the Pencil has chosen a page in the meantime.
    private var pageSettleFocusPending = false
    /// Watches, once a frame, for the scroll that `pageSettlePending` waits on to stop.
    private var pageSettleLink: CADisplayLink?
    private weak var scrollView: UIScrollView?
    /// Whether the teacher's finger or fling is still moving the worksheet. Internal so tests can stand in for a drag.
    lazy var scrollIsMoving: () -> Bool = { [weak self] in
        guard let scrollView = self?.scrollView else { return false }
        return scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating
            || scrollView.isZooming || scrollView.isZoomBouncing
    }
    /// Off from the moment the worksheet starts leaving, so a late throttled frame cannot put a page back on the
    /// student view after the editor has cleared it.
    private var publishing = true
    private var studentPage = 0
    /// EP-49: brings the ink's own zoom to the PDF scale once a zoom settles.
    private var inkScaleWork: DispatchWorkItem?
    /// A zoom's ink redraw is waiting for PencilKit to commit the stroke it holds (EP115).
    private var inkScaleWaitsForPencil = false
    /// EP254: when the page will have been still long enough for its ink to be drawn sharp, and whether that is awaited.
    private var sharpInkDue: CFTimeInterval = 0
    private var sharpInkScheduled = false
    /// True while EmberPad itself swaps a canvas drawing, so the change is not read as new ink.
    var isReplacingStroke = false
    /// EP94: the strokes PencilKit has begun and not yet committed, the Pencil touch now on the glass, and the ink
    /// edits (pen feel, straight line, shape, scribble erase, circle lasso) waiting for both to clear before they
    /// change a page's drawing. Internal for tests.
    var inkFlights = InkFlights()
    weak var pencilTouch: UITouch?
    /// The canvases PencilKit has a stroke of ink down on: from its report that it began one to its report that it
    /// ended (EP144). It leaves a page's tiles as they are for as long, so the landing guard reads them then. Never
    /// an eraser's stroke: PencilKit redraws the page as that erases.
    private var strokesDown: Set<ObjectIdentifier> = []
    private(set) var pendingInkEdits: [PendingInkEdit] = []
    /// Pen strokes PencilKit threw away, whose live pen copies go on the page when the edits land.
    private(set) var recoveredInk: [RecoveredInk] = []
    /// EP98: the strokes the latest landing on `page` gave an undo step of their own before PencilKit had made its
    /// own for them, and the watch for PencilKit's steps, made late, which then take back only those strokes or
    /// nothing, and are dropped. The watch's plain wait is `lateInkStepWait`, and past it only while steps are still
    /// owed, or may still come (EP168, EP180); the strokes are remembered until their late steps are dropped, by the idle watch or by the page's next landing, however long after (EP107).
    private var lateInkSteps: LateInkSteps?
    private struct LateInkSteps {
        let page: Int
        var strokes: Set<InkStrokeID>
        /// The names of the steps the landings gave those strokes: each takes its stroke back too, and is never
        /// PencilKit's late step ("Ink", a held line's, a shape's).
        let ownSteps: Set<String>
        var observer: NSObjectProtocol?
        /// EP168: every page's drawing revision (`scribbleRevisions`) as the landing, and the watch's own drops
        /// since, left it. Past `lateInkStepWait` the watch acts only while the pages are still so.
        var revisions: [Int: Int]
        /// EP180: the landing stopped counting empty steps PencilKit still owed for strokes an earlier landing put
        /// back (`emptyInkStepsOwed`). They can still come, after this landing and past `lateInkStepWait`, so the
        /// watch goes on for them too.
        let mayStillCome: Bool
    }
    /// EP168: the names PencilKit gives the undo steps for its ink, as met by the landings' pops ("Added strokes").
    private var pencilKitStepNames: Set<String> = []
    /// EP146: how many undo steps PencilKit still owes for strokes it threw away that a landing has put back. It
    /// leaves one step that changes nothing for each (measured: 13 for 13 strokes, 50 for 50), among the steps a
    /// landing pops, just below them, or up to half a second after the landing. Each is dropped where it is met, by
    /// that landing or by the idle watch, so the count says how many more there are to drop than
    /// `mostEmptyStepsDropped` and how long to watch; one not met by the next landing is taken as never coming.
    /// Internal for tests.
    private(set) var emptyInkStepsOwed = 0
    /// Pages whose undo or redo may have brought back PencilKit's clear copy of a stroke, to make visible.
    private var clearInkPages: Set<Int> = []
    /// EP217: pages whose capture canvas has strokes committed on it, to land on the page canvas at the pause.
    private var capturedInkPages: Set<Int> = []
    /// EP217: by page, when each stroke the page took from the live pen began (`recoverDiscarded`), while PencilKit
    /// may still commit it late on the capture canvas: that commit is then taken off again (`captureCommitted`).
    private(set) var recoveredFromCapture: [Int: [Date]] = [:]
    /// The most such strokes remembered on a page, the newest. On a slow page a whole burst can go back before PencilKit
    /// commits any of it, and a late commit of one forgotten would stay as a second copy (EP252; before, 16).
    static let mostRecoveredFromCapture = 512
    /// Pages with a waiting pen stroke whose landing shape (`PendingInkEdit.landingPenStroke`) was worked out after
    /// the page was last saved: saved again (`saveLandingPenStrokes`) so the save shows it from the lift (EP156).
    private var pagesAwaitingPenStrokes: Set<Int> = []
    /// Inside `canvasViewDrawingDidChange`, which saves the page itself once its edits are queued.
    private var savingDrawingChange = false
    /// When the latest lift and commit were, which decide when the queued changes may land.
    var inkTiming = InkLandingTiming()
    /// The display frame the queued changes wait for, the pause they wait out, and the check for strokes that never
    /// commit.
    private var inkLandingFrame: CADisplayLink?
    private var inkPauseWait: Timer?
    private var inkFlightCheck: ResponsiveDeadline?
    /// The live pen's stroke for the touch whose commit is being handled, while its edits are queued.
    private var committingLiveID: UInt64?
    /// Every controller that has queued ink changes, for tests to wait on.
    static let inkWorkers = NSHashTable<PDFOverlayPageController>.weakObjects()
    /// EP90: the fountain-pen stroke in progress, watched as a scribble to erase, and the toolbar lasso's own line
    /// round the ink it will erase. Internal for tests and for `ScribblePreview.swift`.
    var scribblePreview: ScribblePreview?
    let scribbleOutline = InkSelectionController.makeLassoPath()
    /// A scribble's judgement is under way off the main thread (EP140, `ScribblePreview.swift`).
    var scribbleJudgementInFlight = false
    var scribbleExpiry: DispatchWorkItem?
    /// Each page's drawing revision, counted on every change to its canvas, so the page's strokes as the scribble
    /// test reads them (`scribbleInkCache`) are read again only when they change.
    var scribbleRevisions: [Int: Int] = [:]
    var scribbleInkCache: ScribbleInk?
    var scribbleInkCachePage: Int?
    /// The thin guide shown while a held highlighter stroke is about to snap straight.
    private let holdGuide = PDFOverlayPageController.makeHoldGuide()
    /// EmberPad's own ink selection, for circle to lasso and the toolbar lasso (EP-29).
    private(set) lazy var inkSelection = InkSelectionController(host: self)
    /// The eraser stroke in progress while "Erase highlighter only" is on, if any.
    private var highlighterErase: HighlighterEraseStroke?
    /// Read-only mode (EP63): the pages take no ink, lasso, eraser, laser, paste or undo. Internal for tests.
    private(set) var readOnly = false
    /// EP153: adds the Teach page the lasso asked for; the editor sets it for a Student copy. Without it the lasso
    /// offers no Teach.
    var onTeach: ((TeachRequest) -> Void)?
    /// EP153: the page edit this worksheet was just reopened by (a Teach), undone once every ink step is.
    var pageUndo: PageUndo?
    /// Two-finger double tap undoes, three-finger double tap redoes. Internal for tests.
    let undoTap = UITapGestureRecognizer()
    let redoTap = UITapGestureRecognizer()
    /// The Pencil's double tap and squeeze. Internal for tests.
    let pencilInteraction = UIPencilInteraction()
    var viewController: UIViewController { self }
    var onPageChange: ((Int) -> Void)?
    var startPage: Int?
    var startPageLeadIn: CGFloat = 0
    var startPageInRecordingColumn = false
    /// EP121: where this worksheet is remembered as left (page, scroll and zoom), read when it appears and written as
    /// it is left. Nil (as in tests) remembers nothing.
    var readingPositions: ReadingPositions?
    /// False until the remembered position has been put back, so PDFKit's first layout on page 1 never overwrites it.
    private var positionRestored = false
    private var lifecycleObservers: [NSObjectProtocol] = []
    /// EP154: the worksheet's notes fit for the view's size (see `WorksheetZoom`), and that size. Nil before the first
    /// layout. Internal for tests.
    private(set) var notesFit: CGFloat?
    private var notesFitSize: CGSize = .zero
    /// EP254: PDFKit's own limit on zooming in, read before the worksheet's is first set (see `setFurthestZoom`).
    private var standardFurthestScale: CGFloat?

    /// EP177: false while this copy lies under the one the canvas shows (`setActive`). Internal for tests.
    private(set) var isActive = true
    /// EP177: this copy's own undo history. Every page canvas finds it up the responder chain, so an undo on the
    /// Student copy never reaches the Teacher copy's ink under it, nor the other way round.
    private let ownUndoManager = UndoManager()
    override var undoManager: UndoManager? { ownUndoManager }

    init(session: DocumentSession, student: StudentDisplayModel, tools: ToolState,
         focusMode: WorksheetFocusMode? = nil, recordingOutline: RecordingOutlineSetting = .shared) {
        self.session = session; self.student = student; self.tools = tools
        self.focusMode = focusMode
        self.recordingOutline = recordingOutline
        super.init(nibName: nil, bundle: nil)
        focusMode?.register(self)
        claimTools()
    }
    required init?(coder: NSCoder) { nil }

    /// The toolbar strip is the only tool source on both 17.5 and 18 (no PKToolPicker): its tool and Clear Page reach
    /// this copy's pages from now on.
    func claimTools() {
        tools.onToolChange = { [weak self] tool in self?.apply(tool) }
        tools.onClearPage = { [weak self] in self?.clearPage() }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        pdfView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pdfView)
        NSLayoutConstraint.activate([
            pdfView.topAnchor.constraint(equalTo: view.topAnchor), pdfView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            pdfView.leadingAnchor.constraint(equalTo: view.leadingAnchor), pdfView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        // EP196: a worksheet with a Teach (Recording) page shows the column while that page is in view. EP209: with
        // the TikTok outline on, every worksheet shows it, from the moment it is switched on.
        if session.record.isRecordingPages || session.pages.pages.contains(where: \.isRecordingPage) { addRecordingColumnGuide() }
        updateRecordingColumnGuideShown()
        recordingOutlineObserver = NotificationCenter.default.addObserver(
            forName: RecordingOutlineSetting.didChange, object: recordingOutline, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateRecordingColumnGuideShown()
                // EP214: the box moved on any worksheet is moved on this one too.
                self?.recordingColumnGuide?.placement = self?.recordingOutline.placement
            }
        }
        pdfView.pageOverlayViewProvider = self // Must precede document assignment.
        pdfView.usePageViewController(false)
        pdfView.isInMarkupMode = true
        // EP-11 continuous layout (design 5.2): vertical scrolling, 16 pt gaps, shadows, canvas chrome.
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        // EP154: the worksheet fits its notes, not its widest page, as GoodNotes does (`fitNotes`), so PDFKit's own
        // fit stays off. How far it zooms out is left as it is: past a whole A3 page. How far in is set with the fit.
        pdfView.autoScales = false
        pdfView.displayBox = .cropBox
        pdfView.pageBreakMargins = UIEdgeInsets(top: 8, left: 24, bottom: 8, right: 24)
        pdfView.pageShadowsEnabled = true
        pdfView.backgroundColor = .emberCanvas
        pdfView.onCanvasFocus = { [weak self] canvas in
            guard let self else { return }
            // The Pencil chose this page, so a scroll that stops later does not move the focus off it.
            self.pageSettleFocusPending = false
            guard self.activeCanvas !== canvas else { return }
            self.focus(canvas)
        }
        pdfView.onCanvasArm = { [weak self] canvas in self?.arm(canvas) }
        pdfView.onFingerDown = { [weak self] in self?.disarm() }
        pdfView.document = session.pdf
        session.drawingDidChange = { [weak self] _, _ in
            // Any visible page's committed ink can be on the student view, not only the focused page's.
            self?.publishPage()
        }
        homeworkMarksObserver = NotificationCenter.default.addObserver(
            forName: DocumentSession.homeworkMarksDidChange, object: session, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.homeworkMarksChanged() }
        }
        pageObserver = NotificationCenter.default.addObserver(forName: .PDFViewPageChanged, object: pdfView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pageChanged() }
        }
        viewportObservers = [Notification.Name.PDFViewVisiblePagesChanged, .PDFViewScaleChanged].map { name in
            NotificationCenter.default.addObserver(forName: name, object: pdfView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.viewportThrottle.signal() }
            }
        }
        viewportObservers.append(NotificationCenter.default.addObserver(forName: .PDFViewScaleChanged, object: pdfView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleInkScale() }
        })
        undoTap.addTarget(self, action: #selector(undoGesture))
        undoTap.numberOfTapsRequired = 2; undoTap.numberOfTouchesRequired = 2
        redoTap.addTarget(self, action: #selector(redoGesture))
        redoTap.numberOfTapsRequired = 2; redoTap.numberOfTouchesRequired = 3
        pdfView.addGestureRecognizer(undoTap); pdfView.addGestureRecognizer(redoTap)
        focusTap.addTarget(self, action: #selector(focusTapped))
        focusTap.numberOfTouchesRequired = 4
        focusTap.allowedTouchTypes = [UITouch.TouchType.direct.rawValue as NSNumber]
        focusTap.cancelsTouchesInView = false
        focusTap.delaysTouchesBegan = false
        focusTap.delegate = self
        pdfView.addGestureRecognizer(focusTap)
        inkSelection.install(in: view, pages: pdfView)
        // Without a PKToolPicker nothing else answers the Pencil, so EmberPad follows
        // the iPad's double-tap and squeeze preferences itself (design 5.4).
        pencilInteraction.delegate = self
        view.addInteraction(pencilInteraction)
        // On the PDF view, an ancestor of every page canvas, so one recogniser sees every page's Pencil touches.
        liveInk.strokeTarget = { [weak self] touch in self?.liveInkCanvas(for: touch) }
        liveInk.onStroke = { [weak self] event in self?.liveInkEvent(event) }
        liveInk.onEstimatedUpdate = { [weak self] updates in self?.liveInkEstimatedUpdate(updates) }
        liveInk.delegate = self
        pdfView.addGestureRecognizer(liveInk)
        laser.onEvent = { [weak self] event in self?.laserEvent(event) }
        laser.delegate = self
        pdfView.addGestureRecognizer(laser)
        laserTrailLayer.zPosition = 9
        view.layer.addSublayer(laserTrailLayer)
        view.layer.addSublayer(laserDot)
        eraserTouch.strokeTarget = { [weak self] touch in self?.eraserStrokeTarget(for: touch) }
        eraserTouch.onStroke = { [weak self] event in self?.eraserTouchEvent(event) }
        eraserTouch.delegate = self
        pdfView.addGestureRecognizer(eraserTouch)
        eraserHover.addTarget(self, action: #selector(eraserHovered(_:)))
        eraserHover.allowedTouchTypes = [UITouch.TouchType.pencil.rawValue as NSNumber]
        eraserHover.delegate = self
        pdfView.addGestureRecognizer(eraserHover)
        wholeStrokeEraserClaim.delegate = self
        pdfView.addGestureRecognizer(wholeStrokeEraserClaim)
        view.layer.addSublayer(eraserCircle)
        updateCanvasInput()
        if !isActive {
            // EP177: loaded under the copy the canvas shows, it takes nothing until it is flipped to.
            pencilInteraction.isEnabled = false
        }
        publishPage()
        onPageChange?(currentPage)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        focusMode?.show(self)
        if let page = startPage {
            startPage = nil
            // After PDFKit's first layout, or `go(to:)` lands on the first page.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                goToPage(page, leadIn: startPageLeadIn)
                if startPageInRecordingColumn { putExcerptAtRecordingColumnTop(page: page) }
                positionRestored = true
            }
        } else if !positionRestored {
            // EP121: a worksheet opens where it was left, in this launch or an earlier one.
            let remembered = readingPositions?.position(for: session.record.id)
            DispatchQueue.main.async { [weak self] in
                // EP177: a copy the flip has already landed somewhere stays there.
                guard let self, !positionRestored else { return }
                remembered?.restore(into: pdfView, indexOfPageID: { [session] id in session.pages.pages.firstIndex { $0.id == id } },
                                    notesFit: notesFit)
                // A remembered place puts its page's left edge at the view's; fitted, the notes stay centred.
                if isAtNotesFit { centreHorizontally() }
                positionRestored = true
            }
        }
        observeLifecycle()
        if let canvas = canvases[currentPage] { focus(canvas) }
        observeScrolling()
        publishPage()
    }

    /// EP195: a Recording Pages worksheet's column, over the PDF view and exactly its size, on the iPad only. EP209:
    /// on any other worksheet it is made the first time the TikTok outline shows it. Internal for tests.
    private(set) var recordingColumnGuide: RecordingColumnGuide?

    @discardableResult
    private func addRecordingColumnGuide() -> RecordingColumnGuide {
        if let recordingColumnGuide { return recordingColumnGuide }
        let guide = RecordingColumnGuide()
        guide.translatesAutoresizingMaskIntoConstraints = false
        // Just above the pages, under the selection, the laser and the eraser's circle, whenever it is made.
        view.insertSubview(guide, aboveSubview: pdfView)
        NSLayoutConstraint.activate([
            guide.topAnchor.constraint(equalTo: pdfView.topAnchor), guide.bottomAnchor.constraint(equalTo: pdfView.bottomAnchor),
            guide.leadingAnchor.constraint(equalTo: pdfView.leadingAnchor), guide.trailingAnchor.constraint(equalTo: pdfView.trailingAnchor)
        ])
        recordingColumnGuide = guide
        guide.paper = recordingColumnPaper()
        // EP214: where the box was left on this iPad, and where a drag on its grip leaves it.
        guide.placement = recordingOutline.placement
        guide.onPlace = { [weak self] placement in self?.recordingOutline.placement = placement }
        return guide
    }

    /// EP196: the guide shows over all of a Recording Pages worksheet, and over any other worksheet only while a Teach
    /// (Recording) page is the page in view. EP209: and over every worksheet while More's TikTok outline is on.
    var showsRecordingColumn: Bool {
        session.record.isRecordingPages || session.page(at: currentPage)?.isRecordingPage == true || recordingOutline.isOn
    }

    private func updateRecordingColumnGuideShown() {
        guard isViewLoaded else { return }
        if showsRecordingColumn {
            addRecordingColumnGuide().isHidden = false
        } else {
            recordingColumnGuide?.isHidden = true
        }
    }

    /// The paper the guide's column must start on: the narrowest page's edges at the notes fit, centred as the PDF
    /// view lays it out, so the column is on the paper of every page and does not move when the page scrolls or zooms.
    private func updateRecordingColumnPaper() {
        guard let guide = recordingColumnGuide else { return }
        guide.paper = recordingColumnPaper()
    }

    /// The narrowest page's edges, and of a page `extraWidth` wide too when given, at the notes fit (see
    /// `updateRecordingColumnPaper`). Nil before the worksheet has laid out.
    private func recordingColumnPaper(extraWidth: CGFloat? = nil) -> ClosedRange<CGFloat>? {
        guard let fit = notesFit, let document = pdfView.document else { return nil }
        let widths = (0..<document.pageCount).compactMap { document.page(at: $0)?.displayedSize.width } + [extraWidth].compactMap { $0 }
        let narrowest = widths.filter { $0 > 0 }.min()
        return narrowest.flatMap { RecordingColumn.paperEdges(viewWidth: pdfView.bounds.width, pageWidth: $0, scale: fit) }
    }

    /// EP196: the recording column in the worksheet view's points, as the guide marks it, where it was moved to (EP214).
    /// Nil before the worksheet has laid out.
    var recordingViewColumn: CGRect? {
        RecordingColumn.viewColumn(viewSize: pdfView.bounds.size, paper: recordingColumnPaper(),
                                   placement: recordingOutline.placement)
    }

    /// EP196: where Teach (Recording)'s question goes on a new page of `template` paper: the recording column as the
    /// worksheet view shows it now, on that page as the PDF view lays it out at the notes fit (centred), from the
    /// Teach origin's height down. EP214: wherever the box was moved to. Nil before the worksheet has laid out.
    func recordingColumn(onNewPageOf template: PaperTemplate) -> CGRect? {
        var size = pdfView.bounds.size
        if let focusMode, focusMode.active, let window = view.window {
            // Teach (Recording) will leave Focus. Place its question for that restored recording frame.
            size.height -= max(0, focusMode.normalPageTop - pdfView.convert(.zero, to: window).y)
        }
        guard let fit = notesFit,
              let column = RecordingColumn.viewColumn(viewSize: size,
                                                      paper: recordingColumnPaper(extraWidth: template.pageSize.width),
                                                      placement: recordingOutline.placement)
        else { return nil }
        return RecordingColumn.pageColumn(column, viewWidth: pdfView.bounds.width, pageSize: template.pageSize, scale: fit,
                                          top: TeachPage.origin(on: template).y)
    }

    /// EP196: scrolls page `index`, a Teach (Recording) page just landed on, so its question's top is at the top of the
    /// recording column on the screen, where the guide marks it.
    private func putExcerptAtRecordingColumnTop(page index: Int) {
        guard let excerpt = session.page(at: index)?.excerpt, let page = session.pdf.page(at: index),
              let column = recordingViewColumn, let scrollView = Self.firstScrollView(in: pdfView) else { return }
        pdfView.layoutIfNeeded()
        let bounds = page.bounds(for: pdfView.displayBox)
        // Page space has its origin at the bottom left; the excerpt's, at the top left.
        let top = pdfView.convert(CGPoint(x: bounds.minX, y: bounds.maxY - excerpt.placedBounds.minY), from: page).y
        let inset = scrollView.adjustedContentInset
        let highest = max(-inset.top, scrollView.contentSize.height + inset.bottom - scrollView.bounds.height)
        scrollView.contentOffset.y = min(max(scrollView.contentOffset.y + top - column.minY, -inset.top), highest)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        fitNotes()
        updateRecordingColumnPaper()
        observeScrolling()
        restoreFocusLayout()
        viewportThrottle.signal() // Rotation and split-view resizes move the visible rect too.
        scheduleSharpInk()
    }

    var allowsFocusMode: Bool {
        !readOnly && pdfView.isUserInteractionEnabled && !session.record.isRecordingPages
            && session.page(at: currentPage)?.isRecordingPage != true
    }

    /// Capture a PDF point in window coordinates before SwiftUI removes/restores chrome. PDFKit otherwise
    /// recentres during the resize. The top inset supplies the newly exposed room even at the first page's top.
    func prepareFocusLayout(entering: Bool) {
        guard let window = view.window, let scrollView = Self.firstScrollView(in: pdfView),
              let page = pdfView.page(for: CGPoint(x: pdfView.bounds.midX, y: 0), nearest: true) else { return }
        let top = CGPoint(x: pdfView.bounds.midX, y: 0)
        normalPageTop = focusMode?.normalPageTop ?? pdfView.convert(.zero, to: window).y
        normalSafeAreaTop = focusMode?.normalSafeAreaTop ?? window.safeAreaInsets.top
        if entering { normalScrollInset = scrollView.contentInset.top }
        focusLayoutEntering = entering
        focusAnchor = (page, pdfView.convert(top, to: page), pdfView.convert(top, to: window).y)
    }

    private func restoreFocusLayout() {
        guard let anchor = focusAnchor, let window = view.window,
              let scrollView = Self.firstScrollView(in: pdfView) else { return }
        let origin = pdfView.convert(.zero, to: window).y
        let target = focusLayoutEntering ? CGFloat(0) : normalPageTop
        scrollView.contentInset.top = normalScrollInset + (focusLayoutEntering ? max(0, normalPageTop - origin) : 0)
        pdfView.layoutIfNeeded()
        let now = pdfView.convert(pdfView.convert(anchor.point, from: anchor.page), to: window).y
        scrollView.contentOffset.y += now - anchor.screenY
        // Status-bar and SwiftUI layout can arrive separately; retain the anchor until both have settled.
        let safeAreaTop = focusLayoutEntering ? CGFloat(0) : normalSafeAreaTop
        if abs(origin - target) < 0.5, abs(window.safeAreaInsets.top - safeAreaTop) < 0.5 {
            focusAnchor = nil
        }
    }

    /// PDFView scrolls inside its own scroll view. Watching its content offset catches every scroll and zoom frame,
    /// including deceleration, which the visible-pages and scale notifications miss.
    private func observeScrolling() {
        guard scrollObservation == nil, let scrollView = Self.firstScrollView(in: pdfView) else { return }
        self.scrollView = scrollView
        // EP157: a tap on the status bar (iPadOS scroll-to-top) never sends the worksheet back to page 1 mid-lesson.
        scrollView.scrollsToTop = false
        scrollObservation = scrollView.observe(\.contentOffset, options: []) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.viewportThrottle.signal()
                self?.scheduleSharpInk()
            }
        }
    }

    /// EP154: on the first layout, and when the view changes size (rotation, split view), fits the worksheet's notes to
    /// its width, unless the teacher has zoomed since it last did: then their zoom stays, as with PDFKit's fit before.
    private func fitNotes() {
        let size = pdfView.bounds.size
        guard size.width > 0, size.height > 0, size != notesFitSize,
              let fit = WorksheetZoom.notesFit(for: pdfView, pages: session.pages) else { return }
        let fitted = notesFit.map { WorksheetZoom.isFitted(pdfView.scaleFactor, fit: $0) } ?? true
        notesFitSize = size
        notesFit = fit
        setFurthestZoom(fit: fit)
        guard fitted else { return }
        zoomKeepingTop(to: fit)
        centreHorizontally()
    }

    /// EP254: sets how far the worksheet zooms in, with each new notes fit, so before a remembered zoom is restored or a
    /// copy flip lands (both are held to it). A worksheet zoomed past the new limit, as one at the limit in landscape is
    /// once the iPad is upright, comes back to it here rather than at the next pinch.
    private func setFurthestZoom(fit: CGFloat) {
        let standard = standardFurthestScale ?? pdfView.maxScaleFactor
        standardFurthestScale = standard
        let furthest = WorksheetZoom.furthestScale(fit: fit, standard: standard)
        if pdfView.scaleFactor > furthest { zoomKeepingTop(to: furthest) }
        pdfView.maxScaleFactor = furthest
    }

    /// Zooms to `scale`. PDFKit zooms about the view's centre; the point at the top of the view stays there instead.
    private func zoomKeepingTop(to scale: CGFloat) {
        let top = CGPoint(x: pdfView.bounds.midX, y: pdfView.bounds.minY)
        let page = pdfView.page(for: top, nearest: true)
        let point = page.map { pdfView.convert(top, to: $0) }
        pdfView.scaleFactor = scale
        pdfView.layoutIfNeeded()
        if let page, let point, let scrollView = Self.firstScrollView(in: pdfView) {
            let inset = scrollView.adjustedContentInset
            let lowest = -inset.top
            let highest = max(lowest, scrollView.contentSize.height + inset.bottom - scrollView.bounds.height)
            let moved = pdfView.convert(point, from: page).y - top.y
            scrollView.contentOffset.y = min(max(scrollView.contentOffset.y + moved, lowest), highest)
        }
    }

    /// The worksheet is at its notes fit: the teacher has not zoomed.
    var isAtNotesFit: Bool { notesFit.map { WorksheetZoom.isFitted(pdfView.scaleFactor, fit: $0) } ?? false }

    /// EP154: a page wider than the view (an A3 page beside A4 notes) overflows it evenly on both sides, so the notes
    /// sit in the middle, as in GoodNotes. A worksheet no wider than the view PDFKit centres itself.
    private func centreHorizontally() {
        guard let scrollView = Self.firstScrollView(in: pdfView) else { return }
        pdfView.layoutIfNeeded()
        let inset = scrollView.adjustedContentInset
        let spare = scrollView.contentSize.width + inset.left + inset.right - scrollView.bounds.width
        guard spare > 0 else { return }
        scrollView.contentOffset.x = spare / 2 - inset.left
    }

    static func firstScrollView(in view: UIView) -> UIScrollView? {
        for subview in view.subviews {
            if let scrollView = subview as? UIScrollView { return scrollView }
            if let nested = firstScrollView(in: subview) { return nested }
        }
        return nil
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        publishing = true
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if pageSettlePending { settlePageChange(focusing: false) }
        saveReadingPosition()
        landInkEdits()
        cancelInkLandingWaits()
        publishing = false
        inkScaleWork?.cancel()
        inkScaleWork = nil
        finishHighlighterErase()
        viewportThrottle.cancel()
        liveStroke = nil
        student.cancelLiveStroke()
        livePen.cancel()
        clearScribblePreview()
        hideLaser(animated: false)
        clearLaserTrail()
        hideEraserCircle()
    }

    /// EP121: remembers where this worksheet is in view. Leaving it, a page edit and the app going to the background
    /// all save, so a relaunch after the app was ended in the background still opens here.
    func saveReadingPosition() {
        guard positionRestored, let readingPositions,
              let position = ReadingPosition.capture(from: pdfView, pageID: { [session] in session.page(at: $0)?.id },
                                                     notesFit: notesFit) else { return }
        readingPositions.save(position, for: session.record.id)
    }

    private func observeLifecycle() {
        guard lifecycleObservers.isEmpty else { return }
        lifecycleObservers = [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.saveReadingPosition() }
            }
        }
    }

    deinit {
        if let pageObserver { NotificationCenter.default.removeObserver(pageObserver) }
        if let recordingOutlineObserver { NotificationCenter.default.removeObserver(recordingOutlineObserver) }
        if let homeworkMarksObserver { NotificationCenter.default.removeObserver(homeworkMarksObserver) }
        lifecycleObservers.forEach(NotificationCenter.default.removeObserver)
        viewportObservers.forEach(NotificationCenter.default.removeObserver)
        scrollObservation?.invalidate()
        if let observer = lateInkSteps?.observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// Ink canvases stay light in both themes, so black ink never inverts on the
    /// white page (design 5.2 dark-mode rule). Every canvas is created here.
    static func styleCanvas(_ canvas: PKCanvasView) {
        canvas.overrideUserInterfaceStyle = .light
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
    }

    /// The overlay holds a `PageInkView` holding the page's canvas, so PDFKit can size it freely while the canvas
    /// inside keeps its own zoom (EP-49). Returning the canvas itself would let PDFKit reset that zoom on layout. The
    /// overlay keeps the ink view upright on a turned page (EP164, `PageOverlayView`).
    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> UIView? {
        let index = session.pdf.index(for: page)
        guard index != NSNotFound else { return nil }
        if let existing = pageViews[index] { return existing }
        let pageView = PageInkView(pageSize: page.displayedSize)
        pageView.setPDFScale(pdfView.scaleFactor)
        let canvas = pageView.canvas
        Self.styleCanvas(canvas)
        canvas.isScrollEnabled = false
        canvas.drawingPolicy = .pencilOnly
        canvas.maximumSupportedContentVersion = .latest
        canvas.drawing = session.drawing(on: index)
        restoreClearInk(on: canvas, page: index)
        canvas.tool = tools.pencilTool
        canvas.delegate = self
        canvas.addGestureRecognizer(makeHoldRecognizer())
        inkSelection.prepare(canvas)
        pageView.landedStrokeIsOnPage = { [weak self, weak canvas] id, bounds in
            self?.landedStrokeIsOnPage(id, at: bounds, canvas: canvas) ?? false
        }
        pageView.pageStrokeIsDown = { [weak self, weak canvas] in
            canvas.map { self?.strokesDown.contains(ObjectIdentifier($0)) ?? false } ?? false
        }
        pageView.mayReadPageInk = { [weak self] in self?.pencilIsDown == false }
        pageView.inkIsBeingErased = { [weak self, weak canvas] in
            guard let self, let canvas else { return false }
            return self.eraserStrokeSpace.map { $0 === canvas.pageSpace } ?? false || self.highlighterErase?.canvas === canvas
                || self.wholeStrokeErase?.canvas === canvas || self.unlandedErase?.canvas === canvas
        }
        // EP217: the pen, the highlighter and the Shape tool write on the page's capture canvas.
        pageView.captureWillTakeInput = { [weak self, weak canvas] capture in
            guard let self, let canvas else { return }
            Self.styleCanvas(capture)
            capture.tool = canvas.tool
            capture.delegate = self
            capture.drawingGestureRecognizer.isEnabled = false
            Self.turnOffPencilKitSelection(on: capture)
            if self.canvases.values.contains(where: { $0 === canvas }) {
                self.setInput(on: canvas, focused: canvas === self.armedCanvas || canvas === self.activeCanvas && !self.readOnly)
            }
        }
        pageView.captureWillEmpty = { [weak self] capture in self?.dropCaptureSteps(capture) }
        pageView.prepareCapture()
        canvases[index] = canvas
        let overlay = PageOverlayView(inkView: pageView)
        overlay.homeworkMarks = session.homeworkMarks[index] ?? []
        pageViews[index] = overlay
        scheduleSharpInk()
        pdfView.visibleCanvases = Array(canvases.values)
        updateCanvasInput()
        return overlay
    }

    func pdfView(_ pdfView: PDFView, willDisplayOverlayView overlayView: UIView, for page: PDFPage) {
        // While a scroll's page change waits to settle, the settle focuses the page instead.
        if let canvas = (overlayView as? PageOverlayView)?.inkView.canvas, session.pdf.index(for: page) == currentPage, !pageSettlePending {
            focus(canvas)
        }
    }

    func pdfView(_ pdfView: PDFView, willEndDisplayingOverlayView overlayView: UIView, for page: PDFPage) {
        guard let canvas = (overlayView as? PageOverlayView)?.inkView.canvas else { return }
        // Saving already happened through the model delegate; this callback only releases views.
        let index = session.pdf.index(for: page)
        if canvases[index] === canvas { landInkEdits() }
        inkFlights.remove(canvas: ObjectIdentifier(canvas))
        strokesDown.remove(ObjectIdentifier(canvas))
        if let pageView = canvas.superview as? PageInkView {
            for capture in [pageView.capture].compactMap({ $0 }) + pageView.leavingCaptures {
                strokesDown.remove(ObjectIdentifier(capture))
                dropCaptureSteps(capture)
            }
        }
        if highlighterErase?.canvas === canvas { finishHighlighterErase() }
        if wholeStrokeErase?.canvas === canvas { finishWholeStrokeErase() }
        inkSelection.canvasWillLeave(canvas)
        livePen.remove(page: index)
        if scribblePreview?.page == index, canvases[index] === canvas { clearScribblePreview() }
        if canvases[index] === canvas {
            canvases.removeValue(forKey: index)
            pageViews.removeValue(forKey: index)
            recoveredFromCapture[index] = nil
        }
        self.pdfView.visibleCanvases = Array(canvases.values)
    }

    func canvasViewDrawingDidChange(_ changed: PKCanvasView) {
        // EP217: a commit on a capture canvas is one on its page; its page canvas's tiles are not redrawn for it.
        guard case let (page, canvasView)? = pageCanvas(of: changed) else { return }
        if changed === canvasView { (canvasView.superview as? PageInkView)?.pageDrawingDidChange() }
        scribbleRevisions[page, default: 0] += 1
        checkLivePenLeftPage(page)
        guard !isReplacingStroke else { return }
        if changed !== canvasView { capturedInkPages.insert(page) }
        // EP94: a change to the drawing lands only on a later display frame than this.
        inkTiming.lastCommit = CACurrentMediaTime()
        savingDrawingChange = true
        defer {
            savingDrawingChange = false
            saveLandingPenStrokes()
        }
        // EP94: the drawing is read once for the whole change. Every read of `canvas.drawing` copies each stroke on
        // the page, and the checks below used to make seven to ten of them per stroke. EP217: the page's ink is its
        // canvas's strokes, then those waiting on its capture canvas.
        // The strokes are read from each canvas's own drawing, never from one made of both: PencilKit keeps a stroke's
        // bounds worked out only on the strokes it holds, and a stroke copied into a new drawing works them out again
        // when the scribble preview next reads them, for every stroke on the page, while the Pencil is down.
        let strokes = changed === canvasView ? inkStrokes(of: canvasView) : captureCommitted(on: canvasView, page: page)
        let drawing = changed === canvasView && strokes.count == canvasView.drawing.strokes.count
            ? canvasView.drawing : PKDrawing(strokes: strokes)
        if let erase = highlighterErase, erase.canvas === canvasView {
            // Only highlighter strokes are on the canvas; the page keeps its set-aside ink.
            erase.changed = true
            inkSelection.pageDidChange(page)
            session.update(HighlighterOnlyErase.merge(before: erase.before, erased: drawing), page: page)
            if erase.lifted {
                // The partial eraser's cut, committed after the lift: the pen ink can go back now.
                erase.pendingFinish?.cancel()
                erase.pendingFinish = nil
                DispatchQueue.main.async { [weak self] in self?.eraserStrokeDone() }
            }
            return
        }
        inkSelection.pageDidChange(page)
        let undoManager = inkSelection.undoManagerOverride ?? canvasView.undoManager
        let replaying = undoManager?.isUndoing == true || undoManager?.isRedoing == true
        // The page as saved before this change, less any strokes PencilKit took back in it.
        let previousCount = session.drawing(on: page).strokes.count
            - (replaying ? 0 : followTakenBackInk(page: page, strokes: strokes))
        defer { committingLiveID = nil }
        if !replaying, strokes.count == previousCount + 1, let stroke = strokes.last {
            // PencilKit committed a new stroke: it no longer holds it.
            committingLiveID = inkFlights.committed(canvas: ObjectIdentifier(canvasView),
                                                    creationDate: stroke.path.creationDate)?.liveID
        }
        // EP118: the hold and stroke latches read below are those of the touch that drew this stroke, which on a slow
        // iPad may have lifted before the touch now down began.
        let hold = Self.holdRecognizer(on: canvasView)
        hold?.beginCommit(createdAt: !replaying && strokes.count == previousCount + 1 ? strokes.last?.path.creationDate : nil)
        defer { hold?.endCommit() }
        // Read before the snaps consume it: this change is a stroke the Pencil just drew.
        let drawn = hold?.pencilStroke ?? false
        // The Shape tool's strokes become shapes (EP64); they are never lines to straighten or loops to lasso. A
        // scribble goes first, held or not: the erase it previewed while drawn is the one it does (EP90).
        let taken = tools.current == .shape
            ? makeShapeIfDrawn(canvasView, page: page, previousCount: previousCount, strokes: strokes)
            : eraseIfScribbled(canvasView, page: page, previousCount: previousCount, drawn: drawn, strokes: strokes)
                || straightenIfHeld(canvasView, page: page, previousCount: previousCount, strokes: strokes)
        applyPenFeel(canvasView, page: page, previousCount: previousCount, taken: taken, strokes: strokes)
        session.update(savedDrawing(drawing, strokes: strokes, page: page), page: page)
        pagesAwaitingPenStrokes.remove(page)
        if replaying, strokes.count > previousCount {
            // Undo and redo bring strokes back exactly as they were, never tapered twice; a clear one is made visible.
            clearInkPages.insert(page)
        }
        // Anything still queued may land once this commit's frame is past.
        scheduleInkLanding()
        inkScaleAfterCommit()
    }

    /// After PencilKit commits a new pen stroke, queues its swap, as one undo step named "Ink", for the stroke the
    /// live pen drew from the same Pencil samples (`LivePen`), now with its end tip; the same way the straight
    /// highlighter swaps its line. PencilKit's own ink for it was never seen. Without live samples for it, the
    /// committed points take the pen feel instead (`PenFeel.reshaped`). A stroke already `taken` (snapped straight,
    /// a scribble or a lasso) has its own edit queued, which the live pen waits for in the same way.
    private func applyPenFeel(_ canvas: PKCanvasView, page: Int, previousCount: Int, taken: Bool, strokes: [PKStroke]) {
        guard !taken, strokes.count == previousCount + 1, let stroke = strokes.last,
              PenFeel.isPenInk(stroke.ink.inkType) else { return }
        let undoManager = inkSelection.undoManagerOverride ?? canvas.undoManager
        // Undo and redo bring strokes back exactly as they were, never tapered twice.
        guard undoManager?.isUndoing != true, undoManager?.isRedoing != true else { return }
        let settings = tools.settings
        enqueueInkEdit(page: page, index: strokes.count - 1, stroke: stroke,
                       kind: .penFeel(settings.penFeel, toolWidth: settings.penWidth, color: settings.penColor))
    }

    /// Whatever the swap left behind, PencilKit's clear copy of a pen stroke, takes the pen colour back, so written
    /// ink is never invisible. Not an undo step: the stroke is the one the page already has. Only for a canvas just
    /// made, which holds no stroke in flight; later clear ink is made visible as edits land (EP94).
    private func restoreClearInk(on canvas: PKCanvasView, page: Int) {
        guard let restored = PenFeel.restoringClearInk(in: canvas.drawing) else { return }
        isReplacingStroke = true
        canvas.drawing = restored
        isReplacingStroke = false
        session.update(restored, page: page)
    }

    /// The page drew its ink: the live pen's committed strokes there that the page now shows itself leave.
    /// EP113: only those. The report can come for an earlier drawing PencilKit was still drawing, before the strokes'
    /// own tiles are redrawn; the others leave once the page shows them (the handover, or `expire`).
    /// EP217: the page canvas now redraws once per landing, and can report before its tiles show the strokes; the
    /// capture canvas's next report, for the next stroke, is then the moment the page is seen to show them.
    func canvasViewDidFinishRendering(_ canvasView: PKCanvasView) {
        let owner = pageCanvas(of: canvasView)
        let pageView = (owner?.canvas ?? canvasView).superview as? PageInkView
        if owner?.canvas ?? canvasView === canvasView { pageView?.pageDidFinishRendering() }
        guard let page = owner?.page,
              livePen.strokes.contains(where: { $0.page == page && $0.committedAt != nil }) else { return }
        livePen.rendered(page: page) { pageView?.hasDrawn(liveStroke: $0.id) ?? true }
        showLivePen(page: page)
    }

    /// Once this turn is over, the live strokes on `page` whose landed stroke has left it (erased, undone) go (EP113).
    /// Not at once: a landing changes the drawing several times on the way (its undo pops and checks).
    private func checkLivePenLeftPage(_ page: Int) {
        guard livePen.hasLanded(page: page), !livePenLeftPageChecks.contains(page) else { return }
        livePenLeftPageChecks.insert(page)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.livePenLeftPageChecks.remove(page)
            guard self.livePen.hasLanded(page: page), let canvas = self.canvases[page] else { return }
            // The pen ink set aside while the highlighter-only eraser is down is still the page's (EP71).
            if let erase = self.highlighterErase, erase.canvas === canvas { return }
            // Read back from PencilKit, one stroke's creation date can differ by a little (`sameCreation`).
            let onPage = self.inkStrokes(of: canvas).map(\.path.creationDate)
            let isOnPage: (Date) -> Bool = { date in
                onPage.contains { abs($0.timeIntervalSince(date)) <= LivePenStrokes.sameCreation }
            }
            if self.livePen.leftPage(page: page, onPage: isOnPage) { self.showLivePen(page: page) }
        }
    }

    /// Whether live stroke `id`'s landed stroke is on `canvas`'s drawing now, where its layer draws it (`bounds`, in
    /// page points), not moved by the lasso since (EP113). Not while the highlighter-only eraser has the pen ink set
    /// aside (EP71), nor for a stroke that does not know what it landed as.
    private func landedStrokeIsOnPage(_ id: UInt64, at bounds: CGRect, canvas: PKCanvasView?) -> Bool {
        guard let canvas, let landedAs = livePen.stroke(id: id)?.landedAs else { return false }
        if let erase = highlighterErase, erase.canvas === canvas { return false }
        let near: CGFloat = 4
        return canvas.drawing.strokes.contains { stroke in
            guard abs(stroke.path.creationDate.timeIntervalSince(landedAs)) <= LivePenStrokes.sameCreation else { return false }
            let on = stroke.renderBounds
            return abs(on.midX - bounds.midX) <= near && abs(on.midY - bounds.midY) <= near
                && abs(on.width - bounds.width) <= near && abs(on.height - bounds.height) <= near
        }
    }

    func undo() {
        guard !readOnly else { return }
        finishWholeStrokeErase()
        // EP126: never on a page whose selected ink a drag holds lifted off it.
        if inkSelection.holdsLiftedInk { inkSelection.dismiss() }
        landInkEdits()
        if let undoManager = activeCanvas?.undoManager, undoManager.canUndo {
            stepPastEmptySteps(can: { undoManager.canUndo }, undoManager.undo)
            return
        }
        // EP153: below every ink step, the Teach that opened these pages. A page edit starts the undo history afresh,
        // so it is always the first step taken, and it never sits among the ink steps a landing pops and drops.
        if let pageUndo, let active = activeCanvas, canvases[pageUndo.page] === active, pageUndo.perform() { self.pageUndo = nil }
    }
    func redo() {
        guard !readOnly else { return }
        finishWholeStrokeErase()
        if inkSelection.holdsLiftedInk { inkSelection.dismiss() }
        landInkEdits()
        guard let undoManager = activeCanvas?.undoManager else { return }
        stepPastEmptySteps(can: { undoManager.canRedo }, undoManager.redo)
    }

    /// EP118: one undo or redo always changes the ink. After 72 fast brackets on an iPad Air 4, five undo steps in a
    /// row changed nothing and left no redo behind: not EmberPad's own (each registers its inverse), but steps PencilKit
    /// left where a landing's clean-up (`dropEmptySteps`) does not reach. Every step of EmberPad's own changes a page's
    /// drawing, so a step that changes no page is passed over and the next one taken, up to `mostEmptyStepsSkipped`.
    private func stepPastEmptySteps(can: () -> Bool, _ step: () -> Void) {
        for _ in 0...Self.mostEmptyStepsSkipped where can() {
            // The active page is compared whole; every other page counts its changes (`scribbleRevisions`).
            let canvas = activeCanvas
            let page = canvases.first { $0.value === canvas }?.key
            let others = scribbleRevisions.filter { $0.key != page }
            let drawing = canvas?.drawing
            step()
            let after = canvas?.drawing
            guard scribbleRevisions.filter({ $0.key != page }) == others,
                  after?.strokes.count == drawing?.strokes.count, after == drawing else { return }
        }
    }

    /// How many steps that change nothing one undo or redo passes over at most.
    static let mostEmptyStepsSkipped = 16

    @objc private func undoGesture() { undo() }
    @objc private func redoGesture() { redo() }

    /// The single tool path: every live canvas gets the tool; new canvases take
    /// `tools.pencilTool` when they are created.
    func apply(_ tool: any PKTool) {
        finishWholeStrokeErase()
        // EP113: a new pen colour or width lands nothing. Each waiting swap keeps the ink it was written in, so it
        // lands in its own time, as writing does (EP94). Landed here, in the middle of writing, the drawing was set
        // within a frame of PencilKit's commits, and PencilKit threw away the strokes begun just after; put back
        // later, they went on the page out of the order they were written.
        // EP144: nor does a change between any two tools that write (pen, highlighter, shape). Landing makes drawings
        // and sets the page's on the main thread, and each of those waits while PencilKit saves its replica record
        // (EP114): late in the stress test on the iPad Air, choosing the highlighter just after writing froze the page
        // for 112 to 121 ms, with the next stroke beginning in the same moment. The eraser, the lasso and the laser
        // still land everything first: they act on the page as it is.
        if !Self.keepsWriting(from: canvases.values.first?.tool, to: tool) { landInkEdits() }
        finishHighlighterErase()
        clearScribblePreview()
        inkSelection.dismiss()
        hideEraserCircle()
        for canvas in canvases.values { setTool(tool, on: canvas) }
        updateCanvasInput()
    }

    /// Whether a change from PencilKit tool `old` to `new` goes on writing: both draw ink (the pen in a new colour or
    /// width, the highlighter, the Shape tool), so the edits waiting to land keep waiting. Each holds the ink it was
    /// written in, and none of these tools reads the page.
    static func keepsWriting(from old: (any PKTool)?, to new: any PKTool) -> Bool {
        old is PKInkingTool && new is PKInkingTool
    }

    /// Only the focused page takes Pencil input. The toolbar lasso is
    /// EmberPad's own (EP-29), so with it chosen PencilKit's drawing
    /// recogniser is off and the lasso recogniser takes the Pencil instead.
    /// With the laser pointer (P6) no canvas takes the Pencil at all: the
    /// laser recogniser on the PDF view does, so nothing is ever inked.
    /// In read-only mode (EP63) nothing takes the Pencil, so it scrolls the pages as a finger does.
    private func updateCanvasInput() {
        let lasso = tools.current == .lasso && !readOnly
        let pointing = tools.current == .laser && !readOnly
        // EP99: EmberPad's own whole-stroke eraser takes the Pencil; PencilKit's would erase only what the tip touches.
        let ownEraser = tools.current == .eraser && tools.settings.eraserMode == .wholeStroke && !readOnly
        armedCanvas = nil
        for candidate in canvases.values {
            setInput(on: candidate, focused: candidate === activeCanvas && !readOnly)
            Self.turnOffPencilKitSelection(on: candidate)
        }
        if laser.isEnabled != pointing { laser.isEnabled = pointing }
        if !pointing { hideLaser(animated: false); clearLaserTrail() }
        let erasing = tools.current == .eraser && !readOnly
        if eraserTouch.isEnabled != erasing { eraserTouch.isEnabled = erasing }
        if eraserHover.isEnabled != erasing { eraserHover.isEnabled = erasing }
        if wholeStrokeEraserClaim.isEnabled != ownEraser { wholeStrokeEraserClaim.isEnabled = ownEraser }
        if !erasing { hideEraserCircle() }
        // EP216: the focused page has the patches an erase shows itself with ready before the Pencil comes down.
        if ownEraser, let page = activeCanvas?.superview as? PageInkView {
            DispatchQueue.main.async { page.prepareErasePatches() }
        }
    }

    /// Turns on, or off, the recognisers by which `canvas` takes the Pencil, as `updateCanvasInput` does for the
    /// focused page and the rest.
    private func setInput(on canvas: PKCanvasView, focused: Bool) {
        let lasso = tools.current == .lasso && !readOnly
        let pointing = tools.current == .laser && !readOnly
        let ownEraser = tools.current == .eraser && tools.settings.eraserMode == .wholeStroke && !readOnly
        let drawing = focused && !lasso && !pointing && !ownEraser
        // EP217: a tool that inks writes on the capture canvas; the erasers act on the page canvas itself.
        let capture = (canvas.superview as? PageInkView)?.capture
        let capturing = drawing && capture != nil && canvas.tool is PKInkingTool
        if let capture, capture.drawingGestureRecognizer.isEnabled != capturing {
            capture.drawingGestureRecognizer.isEnabled = capturing
        }
        let onPage = drawing && !capturing
        if canvas.drawingGestureRecognizer.isEnabled != onPage { canvas.drawingGestureRecognizer.isEnabled = onPage }
        if let lassoRecognizer = InkSelectionController.lassoRecognizer(on: canvas), lassoRecognizer.isEnabled != (focused && lasso) {
            lassoRecognizer.isEnabled = focused && lasso
        }
    }

    /// EP151: a touch is landing on `canvas`, and UIKit has not yet said whether it is the Pencil. Its recognisers
    /// are turned on now, while UIKit gathers the ones the touch will reach, so a Pencil's first stroke on a page
    /// that is not focused still draws. Only that: a finger is not focusing the page, and focusing (the first
    /// responder, the tool, the student view) waits for the window to say the touch is the Pencil
    /// (`PageHitTestPDFView.touchesWillBeDelivered`).
    private func arm(_ canvas: PKCanvasView) {
        guard canvas !== activeCanvas, !readOnly else { return }
        if armedCanvas !== canvas { disarm() }
        armedCanvas = canvas
        setInput(on: canvas, focused: true)
    }

    /// The touch that armed a page was a finger, so that page goes back to not taking the Pencil.
    private func disarm() {
        guard let canvas = armedCanvas else { return }
        armedCanvas = nil
        if canvas !== activeCanvas { setInput(on: canvas, focused: false) }
    }

    /// PencilKit has started the eraser on the ink it holds. "Erase highlighter only" set the pen ink aside before
    /// this, when the Pencil touched down (`eraserStrokeTarget`): swapping the canvas's drawing now would cancel the
    /// eraser for the whole stroke, which is how it erased nothing before EP71.
    func canvasViewDidBeginUsingTool(_ canvasView: PKCanvasView) {
        if canvasView.tool is PKInkingTool { strokesDown.insert(ObjectIdentifier(canvasView)) }
        if let erase = highlighterErase, erase.canvas === canvasView { erase.toolBegan = true }
        // EP94: an inking stroke PencilKit will commit; nothing may change this page's drawing until it has. EP217: a
        // stroke on a capture canvas is in flight on its page.
        if canvasView.tool is PKInkingTool, case let (page, canvas)? = pageCanvas(of: canvasView) {
            // The live pen's stroke for the same touch, if it began first, so a loss of this one is known to be it.
            let liveID = tools.current == .pen ? livePen.bindNewest(page: page, now: livePenClock()) : nil
            let began = Date()
            inkFlights.began(canvas: ObjectIdentifier(canvas), at: began, liveID: liveID, onCapture: canvas !== canvasView)
            // EP252: the page's hold recogniser knows its touch, and so a late commit's, by the same moment.
            Self.holdRecognizer(on: canvas)?.strokeBegan(at: began)
        }
    }

    /// The eraser lifted. Waits a turn of the run loop, like the straight-line snap, so PencilKit commits the erase
    /// and closes its undo group before the set-aside ink goes back and the tool switches. PencilKit's partial eraser
    /// commits its cut only after the lift (about 10 ms later on iOS 26.5, over 300 ms on a loaded Simulator), so
    /// under "Erase highlighter only" the pen ink waits for that commit whenever the sweep came near a highlight: put
    /// back sooner, it makes PencilKit throw the cut away and register its own "Pixel Erase" (EP71, EP79). A sweep
    /// clear of every highlight has nothing to commit and finishes on the next turn. `partialEraseCommitWait` only
    /// bounds a wait for a commit that never comes, and counts only time the app was running (`ResponsiveDeadline`),
    /// so a stall right after the lift cannot use it up before PencilKit's commit lands (EP89).
    func canvasViewDidEndUsingTool(_ canvasView: PKCanvasView) {
        strokesDown.remove(ObjectIdentifier(canvasView))
        let canvas = pageCanvas(of: canvasView)?.canvas ?? canvasView
        inkFlights.ended(canvas: ObjectIdentifier(canvas), cancelled: pencilTouch?.phase == .cancelled)
        inkTiming.lastLift = CACurrentMediaTime()
        // A stroke PencilKit never commits is found by checking again while nothing else happens.
        if !inkFlights.isEmpty { armInkFlightCheck() }
        guard tools.current == .eraser else { return }
        if let erase = highlighterErase, erase.canvas === canvasView, tools.settings.eraserMode == .partial {
            erase.lifted = true
            afterHighlighterEraseLiftForTesting?()
            erase.pendingFinish = ResponsiveDeadline(after: Self.partialEraseCommitWait) { [weak self] in
                self?.eraserStrokeDone()
            }
            // A turn later, so the lift's own eraser samples are in the sweep.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.highlighterErase === erase, let pending = erase.pendingFinish,
                      !HighlighterOnlyErase.sweep(erase.sweep, reach: erase.reach, mayCut: erase.canvas.drawing) else { return }
                pending.cancel()
                self.eraserStrokeDone()
            }
            return
        }
        DispatchQueue.main.async { [weak self] in self?.eraserStrokeDone() }
    }

    /// The longest a highlighter-only partial erase that came near a highlight waits after the lift for PencilKit's
    /// commit, in seconds of responsive time. The commit normally ends the wait within milliseconds (EP79; 0.3 before,
    /// which a loaded Simulator overran). 5 rather than 2 (EP89) also covers a stall of PencilKit's own draw queue
    /// while the main thread runs on; it only ever runs out on a sweep that came near a highlight but cut nothing.
    static let partialEraseCommitWait: TimeInterval = 5

    /// Runs on a highlighter-only partial eraser's lift, before the commit wait starts; tests stall the app here.
    var afterHighlighterEraseLiftForTesting: (() -> Void)?

    /// Whether a highlighter-only eraser stroke is still holding the pen ink aside, for tests.
    var highlighterErasePending: Bool { highlighterErase != nil }

    /// One eraser stroke is over: the set-aside ink goes back and, with "Back to last tool on lift", the tool switches.
    private func eraserStrokeDone() {
        finishHighlighterErase()
        tools.eraserLifted()
    }

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        guard !readOnly else { return }
        tools.handlePencil(UIPencilInteraction.preferredTapAction, gesture: .doubleTap)
    }

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        // Act once, when the squeeze completes.
        guard squeeze.phase == .ended, !readOnly else { return }
        tools.handlePencil(UIPencilInteraction.preferredSqueezeAction, gesture: .squeeze)
    }

    func focus(_ canvas: PKCanvasView, takingFirstResponderLater: Bool = false) {
        activeCanvas = canvas
        if let page = canvases.first(where: { $0.value === canvas })?.key {
            studentPage = page
            publishPage()
        }
        // The tool first: setting it can turn PencilKit's drawing recogniser back on, which the input rules then settle.
        setTool(tools.pencilTool, on: canvas)
        updateCanvasInput()
        // First responder keeps undo on the touched page. Read-only leaves it unset, so no keyboard or system undo
        // gesture reaches the ink, as does lying under the copy the canvas shows (EP177).
        if !readOnly, isActive {
            if takingFirstResponderLater {
                DispatchQueue.main.async { [weak self, weak canvas] in
                    guard let self, let canvas, self.isActive, !self.readOnly, self.activeCanvas === canvas else { return }
                    canvas.becomeFirstResponder()
                }
            } else {
                canvas.becomeFirstResponder()
            }
        }
    }

    // MARK: The Pencil's capture canvas (EP217)

    /// The page a canvas PencilKit reports on belongs to, with that page's canvas: the canvas itself, or the page
    /// canvas a capture canvas (`PageInkView.capture`) lies in, taking input or leaving.
    func pageCanvas(of canvasView: PKCanvasView) -> (page: Int, canvas: PKCanvasView)? {
        if let page = canvases.first(where: { $0.value === canvasView })?.key { return (page, canvasView) }
        guard let canvas = canvasView.superview as? PKCanvasView, (canvas.superview as? PageInkView)?.isCapture(canvasView) == true,
              let page = canvases.first(where: { $0.value === canvas })?.key else { return nil }
        return (page, canvas)
    }

    /// The page's ink as PencilKit holds it now: the page canvas's strokes, then those waiting on its capture canvas.
    /// Every stroke index a waiting edit keeps counts in this.
    func inkDrawing(of canvas: PKCanvasView) -> PKDrawing {
        guard let waiting = (canvas.superview as? PageInkView)?.capture?.drawing, !waiting.strokes.isEmpty else {
            return canvas.drawing
        }
        return PKDrawing(strokes: canvas.drawing.strokes + waiting.strokes)
    }

    /// The page's strokes as PencilKit holds them now (`inkDrawing`), read from each canvas's own drawing: a stroke
    /// keeps the bounds PencilKit has worked out for it, which a copy in a drawing made of both works out again.
    func inkStrokes(of canvas: PKCanvasView) -> [PKStroke] {
        let onPage = canvas.drawing.strokes
        guard let waiting = (canvas.superview as? PageInkView)?.capture?.drawing.strokes, !waiting.isEmpty else { return onPage }
        return onPage + waiting
    }

    /// The page's ink as its capture canvas commits a stroke (EP217). On a slow run loop PencilKit can commit a stroke
    /// after the page has already taken it from the live pen (`recoverDiscarded`). On the page canvas, setting the
    /// drawing at that landing made PencilKit drop the stroke; the capture canvas is not set then, so the commit still
    /// arrives there. It is taken off the capture again, so the stroke is never on the page twice. The commit is known
    /// by when its stroke began, and is never taken for a neighbour begun a few milliseconds away (EP252).
    private func captureCommitted(on canvas: PKCanvasView, page: Int) -> [PKStroke] {
        let onPage = canvas.drawing.strokes
        guard let capture = (canvas.superview as? PageInkView)?.capture,
              var began = recoveredFromCapture[page], !began.isEmpty else { return inkStrokes(of: canvas) }
        let waiting = capture.drawing.strokes
        let owners = InkFlights.owners(of: waiting.map(\.path.creationDate), among: inkFlights.penDowns + began)
        let kept = waiting.filter { stroke in
            guard let owner = owners[stroke.path.creationDate],
                  let late = began.firstIndex(of: owner) else { return true }
            began.remove(at: late)
            return false
        }
        recoveredFromCapture[page] = began.isEmpty ? nil : began
        if kept.count < waiting.count {
            isReplacingStroke = true
            capture.drawing = PKDrawing(strokes: kept)
            isReplacingStroke = false
            dropCaptureSteps(capture)
        }
        return onPage + kept
    }

    /// The canvas that takes the Pencil on `canvas`'s page with the tool chosen now: its capture canvas for a tool
    /// that inks, else the page canvas. Internal for tests, which hand it their Pencil strokes.
    func pencilInput(of canvas: PKCanvasView) -> PKCanvasView {
        guard canvas.tool is PKInkingTool, let capture = (canvas.superview as? PageInkView)?.capture else { return canvas }
        return capture
    }

    /// Whether `canvas`'s page takes the Pencil now, on either of its canvases.
    func takesPencil(_ canvas: PKCanvasView) -> Bool {
        canvas.drawingGestureRecognizer.isEnabled
            || (canvas.superview as? PageInkView)?.capture?.drawingGestureRecognizer.isEnabled == true
    }

    /// Gives `canvas` and its capture canvas `tool`.
    private func setTool(_ tool: any PKTool, on canvas: PKCanvasView) {
        canvas.tool = tool
        (canvas.superview as? PageInkView)?.capture?.tool = tool
    }

    /// Clears the undo steps PencilKit made for the strokes on `capture`, kept apart from the page's history
    /// (`CaptureCanvasView`): its strokes have landed on the page canvas with steps of EmberPad's own, or are about to
    /// (`land`), or it is leaving with its page.
    func dropCaptureSteps(_ capture: CaptureCanvasView) {
        capture.pencilKitSteps.removeAllActions()
    }

    /// Read-only mode (EP63), as GoodNotes': the pages keep scrolling, zooming and following page jumps, but nothing
    /// writes, erases, selects, pastes, points the laser or undoes. A stroke in progress is dropped, and an open
    /// selection closes. The undo history is kept for when editing comes back.
    func setReadOnly(_ readOnly: Bool) {
        guard readOnly != self.readOnly else { return }
        if readOnly { landInkEdits() }
        self.readOnly = readOnly
        focusMode?.show(self)
        if readOnly {
            finishHighlighterErase()
            finishWholeStrokeErase()
            inkSelection.dismiss()
            liveStroke = nil
            student.cancelLiveStroke()
            if let page = livePen.writing?.page {
                livePen.cancel()
                showLivePen(page: page)
            }
            holdGuide.removeFromSuperlayer()
            clearScribblePreview()
            eraserStrokeSpace = nil
            activeCanvas?.resignFirstResponder()
        }
        undoTap.isEnabled = !readOnly
        redoTap.isEnabled = !readOnly
        pencilInteraction.isEnabled = !readOnly && isActive
        inkSelection.pasteMenu.longPress.isEnabled = !readOnly
        updateCanvasInput()
        if !readOnly, isActive, let activeCanvas { activeCanvas.becomeFirstResponder() }
    }

    // MARK: Teach (EP153)

    /// Whether Teach is offered for `lasso` (drawing space) on `page`: on a Student copy that is being edited, when the
    /// lasso holds some of the worksheet's printed content. A Teacher copy never offers it, so no answer can reach a
    /// page the class sees through Teach.
    func canTeach(page: Int, lasso: [CGPoint]) -> Bool {
        guard onTeach != nil, !readOnly, session.record.role == .student, !session.isRetired,
              let entry = session.page(at: page), let pdfPage = session.pdf.page(at: page) else { return false }
        return TeachPage.holdsPrintedContent(lasso: lasso, entry: entry, page: pdfPage) { [session] index in
            session.pages.pages.firstIndex { $0.isOriginal && $0.pdfPage == index }.flatMap { session.pdf.page(at: $0) }
        }
    }

    /// Asks the editor for a Teach page after `page`: what is inside `lasso` there, with `strokes` (the selected ink,
    /// as shown) carried onto it. The page itself is left as it is. EP196: `recording` (Teach (Recording)) puts it on
    /// Recording Pages' paper instead, at the top of the recording column and as wide as it.
    func teach(page: Int, lasso: [CGPoint], strokes: [PKStroke], recording: Bool = false) {
        let template = recording ? TeachPage.recordingPaper : TeachPage.paper
        let area = recording ? recordingColumn(onNewPageOf: template) : nil
        guard canTeach(page: page, lasso: lasso), let entry = session.page(at: page), let pdfPage = session.pdf.page(at: page),
              !recording || area != nil,
              let made = TeachPage.excerpt(lasso: lasso, entry: entry, page: pdfPage, on: template, filling: area) else { return }
        onTeach?(TeachRequest(sourcePage: page, template: template, excerpt: made.excerpt,
                              ink: TeachPage.ink(strokes, by: made.ink), recording: recording))
    }

    // MARK: Search (EP63)

    /// The search highlights are PDFKit's own, drawn by the PDF view under the ink; they never reach the stored PDF,
    /// the thumbnails or the student view, which draw the pages themselves.
    func highlightSearch(_ matches: [PDFSelection], current: Int?) {
        guard !matches.isEmpty else {
            pdfView.highlightedSelections = nil
            return
        }
        pdfView.highlightedSelections = matches.enumerated().compactMap { index, match in
            guard let marked = match.copy() as? PDFSelection else { return nil }
            marked.color = index == current ? Self.currentMatchColor : Self.matchColor
            return marked
        }
    }

    /// Scrolls the match to about 40% down the view, below the Search popover hanging from the header, rather than to
    /// the very top where the popover would cover it.
    func reveal(_ match: PDFSelection) {
        guard let page = match.pages.first else {
            pdfView.go(to: match)
            return
        }
        guard page.rotation == 0, pdfView.scaleFactor > 0 else {
            pdfView.jump(to: match.bounds(for: page), on: page) { pdfView.go(to: match) }
            return
        }
        var target = match.bounds(for: page)
        // Page space runs upwards, so a taller rect reaches above the match and the scroll stops that far above it.
        target.size.height += pdfView.bounds.height * Self.revealDrop / pdfView.scaleFactor
        pdfView.jump(to: target, on: page) { pdfView.go(to: target, on: page) }
    }

    /// How far down the view a revealed search match lands, as a fraction of its height.
    static let revealDrop: CGFloat = 0.4

    /// Every match, as a highlighter would mark it; the chosen one a stronger orange.
    static let matchColor = UIColor(red: 1, green: 0.85, blue: 0.2, alpha: 0.45)
    static let currentMatchColor = UIColor(red: 1, green: 0.55, blue: 0.1, alpha: 0.6)

    func setPageInput(_ enabled: Bool) {
        if !enabled {
            landInkEdits()
            finishHighlighterErase()
            inkSelection.dismiss()
            hideEraserCircle()
            clearScribblePreview()
        }
        pdfView.isUserInteractionEnabled = enabled
    }

    func retire() {
        saveReadingPosition()
        pendingClearPage?.cancel()
        pendingClearPage = nil
        landInkEdits()
        cancelInkLandingWaits()
        setPageInput(false)
        publishing = false
        for canvas in canvases.values { canvas.undoManager?.removeAllActions() }
        inkSelection.undoManagerOverride?.removeAllActions()
    }

    func goToPage(_ index: Int) { goToPage(index, leadIn: 0) }

    /// Shows page `index` from its top, or from `leadIn` points of the view above it (EP153).
    func goToPage(_ index: Int, leadIn: CGFloat) {
        guard let page = session.pdf.page(at: index) else { return }
        pdfView.jump(to: page.bounds(for: pdfView.displayBox), on: page) { pdfView.go(to: page) }
        // EP154: fitted, a page jumped to shows centred, as it opened, however far an A3 page was scrolled sideways.
        if isAtNotesFit { centreHorizontally() }
        guard leadIn > 0, let scrollView = Self.firstScrollView(in: pdfView) else { return }
        pdfView.layoutIfNeeded()
        scrollView.contentOffset.y = max(-scrollView.adjustedContentInset.top, scrollView.contentOffset.y - leadIn)
    }

    private func pageChanged() {
        guard let page = pdfView.currentPage else { return }
        let index = session.pdf.index(for: page)
        guard index != NSNotFound, index != currentPage else { return }
        currentPage = index
        focusMode?.show(self)
        updateRecordingColumnGuideShown()
        guard scrollIsMoving() else { return settlePageChange(focusing: true) }
        // EP151: mid-scroll, only the student view follows at once (Present and the class view keep up with the
        // teacher). Focusing the page, the page pill and the saved reading position wait for the scroll to stop,
        // once, for the page it stops on. A programmatic jump is not a scroll, so it settles at once.
        studentPage = index
        publishPage()
        pageSettlePending = true
        pageSettleFocusPending = true
        guard pageSettleLink == nil else { return }
        let link = CADisplayLink(target: PageSettleTicker(self), selector: #selector(PageSettleTicker.tick(_:)))
        link.add(to: .main, forMode: .common)
        pageSettleLink = link
    }

    /// Called once a frame while a scroll's page change waits; settles it once the worksheet has stopped.
    fileprivate func checkPageSettled() {
        guard pageSettlePending else { return stopPageSettleLink() }
        if !scrollIsMoving() { settlePageChange(focusing: pageSettleFocusPending) }
    }

    private func settlePageChange(focusing: Bool) {
        pageSettlePending = false
        pageSettleFocusPending = false
        stopPageSettleLink()
        // Without focusing, the student view already shows what it should: the page the scroll reached, or the page
        // the Pencil has since chosen.
        if focusing {
            if let canvas = canvases[currentPage] { focus(canvas) }
            else {
                studentPage = currentPage
                publishPage()
            }
        }
        onPageChange?(currentPage)
        saveReadingPosition()
    }

    private func stopPageSettleLink() {
        pageSettleLink?.invalidate()
        pageSettleLink = nil
    }

    /// EP248: the pages here and the page the class sees take the new marks in the same turn.
    private func homeworkMarksChanged() {
        for (index, overlay) in pageViews { overlay.homeworkMarks = session.homeworkMarks[index] ?? [] }
        publishPage()
    }

    private func publishPage() {
        guard publishing, isActive, let page = session.pdf.page(at: studentPage) else { return }
        let size = canvases[studentPage]?.pageSpace.bounds.size ?? page.displayedSize
        // A Teacher copy publishes only the private placeholder; the snapshot type refuses its pages in both framings.
        student.publish(session: session, pageIndex: studentPage, canvasSize: size, viewport: presenterViewport())
    }

    // MARK: Live ink (EP-30)

    /// The live-ink and eraser-circle recognisers only observe, so they run beside every other recogniser,
    /// PencilKit's included. The laser recogniser is not simultaneous: once it has the Pencil, the pages do not
    /// scroll under it.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        let observers: [UIGestureRecognizer] = [liveInk, eraserTouch, eraserHover, focusTap]
        return observers.contains { $0 === gestureRecognizer || $0 === otherGestureRecognizer }
    }

    /// The page space of the canvas a Pencil touch will ink, or nil when it will not: the hit-tested page is not
    /// focused, or the tool is an eraser or the lasso. Touch type is already filtered by the recogniser, so fingers
    /// never get here.
    private func liveInkCanvas(for touch: UITouch) -> UIView? {
        guard let canvas = activeCanvas else {
            liveStroke = nil
            return nil
        }
        return liveInkTarget(at: touch.location(in: canvas.pageSpace), on: canvas)
    }

    /// The page space a Pencil stroke starting at `point` (in `canvas`'s page space) inks, which fixes the stroke's
    /// page and style; nil for anything that will not ink. Internal for tests, which have no touches.
    func liveInkTarget(at point: CGPoint, on canvas: PKCanvasView) -> UIView? {
        liveStroke = nil
        guard publishing, isActive, canvas === activeCanvas, takesPencil(canvas),
              canvas.pageSpace.bounds.contains(point),
              let page = canvases.first(where: { $0.value === canvas })?.key,
              let style = LiveInkStyle(tool: canvas.tool) else { return nil }
        liveStroke = (page, style)
        return canvas.pageSpace
    }

    /// Samples arrive in the canvas's page space, which is the page's ink space.
    private func liveInkEvent(_ event: LiveInkRecognizer.Event) {
        switch event {
        case .began(let samples):
            guard let liveStroke else { return }
            student.beginLiveStroke(session: session, pageIndex: liveStroke.page, style: liveStroke.style,
                                    points: samples.map(\.location))
            if tools.current == .pen {
                let settings = tools.settings
                livePen.begin(page: liveStroke.page, color: settings.penColor, toolWidth: settings.penWidth,
                              settings: settings.penFeel, samples: samples, now: livePenClock())
                // EP94: PencilKit may have begun its stroke for this touch first.
                if let id = livePen.writing?.id, let canvas = canvases[liveStroke.page],
                   inkFlights.bind(canvas: ObjectIdentifier(canvas), liveID: id) {
                    livePen.bind(id: id)
                }
                showLivePen(page: liveStroke.page)
                beginScribblePreview(page: liveStroke.page, samples: samples.map(\.location), liveID: livePen.writing?.id)
            } else {
                clearScribblePreview()
            }
        case .moved(let samples, let predicted):
            guard let liveStroke else { return }
            student.extendLiveStroke(points: samples.map(\.location), predicted: predicted.map(\.location))
            if livePen.writing != nil {
                livePen.extend(samples: samples, predicted: predicted)
                showLivePen(page: liveStroke.page)
            }
            extendScribblePreview(samples: samples.map(\.location))
        case .ended(let samples):
            guard let liveStroke else { return }
            self.liveStroke = nil
            student.endLiveStroke(session: session, points: samples.map(\.location))
            if livePen.writing != nil {
                livePen.lift(samples: samples, now: livePenClock())
                showLivePen(page: liveStroke.page)
                scheduleLivePenExpiry()
                // EP108: the next stroke's layer is made now, while the Pencil is up, not as it comes down.
                let page = liveStroke.page
                DispatchQueue.main.async { [weak self] in self?.pageInkView(page)?.prepareSpareLivePenLayer() }
            }
            liftScribblePreview(samples: samples.map(\.location))
            inkTiming.lastLift = CACurrentMediaTime()
            scheduleInkLanding()
        case .cancelled:
            let page = liveStroke?.page
            liveStroke = nil
            student.cancelLiveStroke()
            clearScribblePreview()
            if livePen.writing != nil {
                livePen.cancel()
                if let page { showLivePen(page: page) }
            }
            // PencilKit will most likely never commit the stroke it began for this touch.
            if let canvas = page.flatMap({ canvases[$0] }) { inkFlights.cancelNewest(canvas: ObjectIdentifier(canvas)) }
            inkTiming.lastLift = CACurrentMediaTime()
            scheduleInkLanding()
        }
    }

    /// The Pencil's late force and angle for samples already drawn (EP219): patches them and redraws the stroke.
    private func liveInkEstimatedUpdate(_ updates: [LiveInkSample]) {
        guard let liveStroke, livePen.update(estimated: updates) else { return }
        showLivePen(page: liveStroke.page)
    }

    /// Draws the live pen's strokes on `page` above its committed ink.
    private func showLivePen(page: Int) {
        guard let view = canvases[page]?.superview as? PageInkView else { return }
        // EP140: each stroke as it is now, shaped only if it is drawn, and then off the main thread.
        view.showLivePenShapes(livePen.shown(page: page)) { id in
            livePen.stroke(id: id).map { stroke in PageInkView.LivePenShape(making: { stroke.shaped }) }
        }
    }

    /// Clears live strokes whose commit or page drawing never came, once they are due.
    private func scheduleLivePenExpiry() {
        livePenExpiry?.cancel()
        guard !livePen.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let pages = self.livePen.pages
            let now = self.livePenClock()
            // While PencilKit holds a stroke it has not committed, any lifted live stroke may be it (EP94). A landed
            // stroke stays drawn until the page draws it (EP108), or, should the page never show doing so, until the
            // Pencil has been up for a while with nothing in flight, long enough for any redraw to be over, and the
            // page has redrawn the stroke's tiles since its drawing last changed. EP113: PencilKit put off redrawing
            // the page for nine seconds after a highlighter stroke it never committed, and a pen line that had landed
            // just before it vanished for four, from this fallback until that redraw. EP254: and has stopped redrawing.
            let quiet = !self.pencilIsDown && self.inkFlights.isEmpty
                && self.inkTiming.lastLift.map { CACurrentMediaTime() - $0 >= LivePenStrokes.timeout } ?? true
            self.livePen.expire(now: now, keepingLifted: !self.inkFlights.isEmpty) { stroke in
                let pageView = self.canvases[stroke.page]?.superview as? PageInkView
                if pageView?.hasDrawn(liveStroke: stroke.id) ?? true { return true }
                return quiet && stroke.committedAt.map { now - $0 >= LivePenStrokes.undrawnTimeout } ?? true
                    && pageView?.hasSettledWithout(liveStroke: stroke.id) ?? true
            }
            pages.forEach { self.showLivePen(page: $0) }
            self.scheduleLivePenExpiry()
        }
        livePenExpiry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + LivePenStrokes.timeout / 2, execute: work)
    }

    // MARK: Eraser circle (EP68)

    /// Shows the eraser's circle centred on `location` (PDF view coordinates), sized for the page whose ink space is
    /// `space`, or for the page under `location` when `space` is nil. Returns false, and hides the circle, when the
    /// eraser is not chosen, the pages are read-only or there is no page there. Internal for tests.
    @discardableResult
    func showEraserCircle(at location: CGPoint, on space: UIView? = nil) -> Bool {
        guard !readOnly, tools.current == .eraser,
              space ?? pageLocation(of: location).flatMap({ canvases[$0.page]?.pageSpace }) != nil else {
            hideEraserCircle()
            return false
        }
        EraserPreview.show(eraserCircle, at: view.convert(location, from: pdfView), diameter: EraserPreview.diameter(for: tools.settings))
        return true
    }

    func hideEraserCircle() { EraserPreview.hide(eraserCircle) }

    /// Whether the eraser circle is showing, for tests.
    var eraserCircleVisible: Bool { !eraserCircle.isHidden }

    /// A Pencil touch with the eraser: watched, in PDF view coordinates, when it lands on a page. The page under it is
    /// already focused by the PDF view's hit test, so it is the page PencilKit erases.
    private func eraserStrokeTarget(for touch: UITouch) -> UIView? {
        let location = touch.preciseLocation(in: pdfView)
        guard let page = pageLocation(of: location)?.page, let canvas = canvases[page],
              showEraserCircle(at: location, on: canvas.pageSpace) else { return nil }
        eraserStrokeSpace = canvas.pageSpace
        // EP254: PencilKit's partial eraser rubs its own tiles out as it goes.
        if tools.settings.eraserMode == .partial { (canvas.superview as? PageInkView)?.hideSharpInk() }
        prepareHighlighterErase(on: canvas)
        beginWholeStrokeErase(on: canvas, page: page)
        return pdfView
    }

    /// UIKit asks every recogniser whether it takes a new touch before it hands the touch to any of them, PencilKit's
    /// included, so the eraser's touch-down sets the pen ink aside here (EP71). `eraserStrokeTarget` does the same for
    /// a touch handed straight to the recogniser.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // EP94: from this moment PencilKit has the touch, before it says it began a stroke (up to 8 ms later).
        if gestureRecognizer === liveInk, Self.isPencil(touch) { pencilTouch = touch }
        if gestureRecognizer === eraserTouch, Self.isPencil(touch),
           let page = pageLocation(of: touch.preciseLocation(in: pdfView))?.page, let canvas = canvases[page] {
            prepareHighlighterErase(on: canvas)
        }
        return true
    }

    /// The touches the eraser circle and "Erase highlighter only" act on.
    static func isPencil(_ touch: UITouch) -> Bool { touch.type == .pencil }

    /// Eraser pen-down on `canvas` with "Erase highlighter only" on: the pen ink leaves the focused page's canvas
    /// before PencilKit starts erasing, the only moment it can (EP71). An erase from the last stroke still waiting for
    /// its commit is finished first, so each stroke is its own undo step.
    private func prepareHighlighterErase(on canvas: PKCanvasView) {
        // EP99: the whole-stroke eraser is EmberPad's own, which leaves pen ink alone itself.
        guard !readOnly, canvas === activeCanvas, tools.current == .eraser, tools.settings.eraserMode == .partial,
              tools.settings.eraseHighlighterOnly else { return }
        if let erase = highlighterErase {
            guard erase.lifted || erase.canvas !== canvas else { return }
            finishHighlighterErase()
        }
        landInkEdits()
        beginHighlighterErase(on: canvas, undoManager: canvas.undoManager)
    }

    /// The circle follows the newest Pencil sample, on and off the page, until the Pencil lifts. Internal for tests.
    func eraserTouchEvent(_ event: LiveInkRecognizer.Event) {
        switch event {
        case .began(let samples), .moved(let samples, _):
            guard let space = eraserStrokeSpace, let newest = samples.last else { return }
            recordHighlighterSweep(samples, on: space)
            sweepWholeStrokeErase(samples, on: space)
            showEraserCircle(at: newest.location, on: space)
        case .ended(let samples):
            if let space = eraserStrokeSpace {
                recordHighlighterSweep(samples, on: space)
                sweepWholeStrokeErase(samples, on: space)
            }
            fallthrough
        case .cancelled:
            eraserStrokeSpace = nil
            hideEraserCircle()
            liftWholeStrokeErase()
            // A touch PencilKit never erased with (it began off the focused page, or was cancelled) still puts the
            // pen ink back; one PencilKit did erase with waits for `canvasViewDidEndUsingTool`, after its commit.
            if let erase = highlighterErase, !erase.toolBegan {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.highlighterErase === erase, !erase.toolBegan else { return }
                    self.finishHighlighterErase()
                }
            }
        }
    }

    /// Adds eraser samples (PDF view coordinates) to a highlighter-only erase's sweep, in the page points of `space`,
    /// with the eraser's reach on that page, so the lift knows whether PencilKit has a cut to commit (EP79).
    private func recordHighlighterSweep(_ samples: [LiveInkSample], on space: UIView) {
        guard let erase = highlighterErase, erase.canvas.pageSpace === space else { return }
        let scale = EraserPreview.pageScale(of: space, in: view)
        guard scale > 0 else { return }
        erase.reach = max(erase.reach, EraserPreview.diameter(for: tools.settings) / 2 / scale)
        erase.sweep.append(contentsOf: samples.map { space.convert($0.location, from: pdfView) })
    }

    @objc private func eraserHovered(_ hover: UIHoverGestureRecognizer) {
        eraserHover(hover.state, at: hover.location(in: pdfView))
    }

    /// Hovering shows the same circle over a page; touching down hands it to the stroke, and leaving hides it. iPads
    /// without Pencil hover never call this. `location` is in PDF view coordinates. Internal for tests.
    func eraserHover(_ state: UIGestureRecognizer.State, at location: CGPoint) {
        guard eraserStrokeSpace == nil else { return }
        switch state {
        case .began, .changed: showEraserCircle(at: location)
        default: hideEraserCircle()
        }
    }

    // MARK: Laser pointer (P6)

    /// A Pencil sample or lift from the laser recogniser, `location` in the PDF view's coordinates. The dot follows
    /// the Pencil on this iPad and, over a page, on the student view. In Trail mode the dot also leaves a fading line
    /// on both. Nothing here touches a drawing. Internal for tests.
    func laserEvent(_ event: LaserPointerRecognizer.Event) {
        let trail = tools.settings.laserMode == .trail
        switch event {
        case .moved(let location):
            let inView = view.convert(location, from: pdfView)
            showLaserDot(at: inView)
            if trail {
                laserTrail.add(inView, on: 0, at: laserClock())
                renderLaserTrail()
            } else {
                laserTrail.breakLine()
            }
            if publishing, let (page, point) = pageLocation(of: location) {
                student.pointLaser(session: session, pageIndex: page, location: point)
                if trail { student.extendLaserTrail(session: session, pageIndex: page, location: point) }
                else { student.breakLaserTrail() }
            } else {
                student.hideLaser()
                student.breakLaserTrail()
            }
        case .lifted:
            hideLaser(animated: true)
            laserTrail.breakLine()
            student.breakLaserTrail()
        }
    }

    /// Brings the iPad trail up to the clock: fully faded points go, the rest are redrawn at their new opacity. The
    /// display link stops once nothing is left. Internal so tests can step the fade.
    func tickLaserTrail() {
        laserTrail.prune(now: laserClock())
        renderLaserTrail()
    }

    private func renderLaserTrail() {
        let now = laserClock()
        laserTrailLayer.frame = view.bounds
        laserTrailLayer.render(laserTrail.pieces(now: now).map { ($0.from, $0.to, $0.opacity) },
                               width: LaserTrailStyle.presenterWidth)
        if laserTrail.isEmpty {
            laserTrailLink?.invalidate()
            laserTrailLink = nil
        } else if laserTrailLink == nil {
            let link = CADisplayLink(target: LaserTrailTicker(self), selector: #selector(LaserTrailTicker.tick(_:)))
            link.add(to: .main, forMode: .common)
            laserTrailLink = link
        }
    }

    /// The laser was put away or the worksheet is leaving: the trail goes at once, here and on the student view.
    private func clearLaserTrail() {
        laserTrail = LaserTrail()
        laserTrailLayer.clear()
        laserTrailLink?.invalidate()
        laserTrailLink = nil
        student.clearLaserTrail()
    }

    /// Whether any of the iPad's laser trail is drawn, for tests.
    var laserTrailVisible: Bool { !laserTrailLayer.isEmpty }

    /// The page under `location` (PDF view coordinates) and the point in that page's ink space, which is its canvas's
    /// page space: the same space as the committed drawing and live ink.
    func pageLocation(of location: CGPoint) -> (page: Int, point: CGPoint)? {
        for (index, canvas) in canvases where canvas.window != nil {
            let space = canvas.pageSpace
            let point = pdfView.convert(location, to: space)
            if space.bounds.contains(point) { return (index, point) }
        }
        return nil
    }

    // MARK: Ink zoom (EP-49)

    /// A zoom changed the PDF scale. The ink is redrawn for it once the zoom settles, not on every pinch frame.
    private func scheduleInkScale() {
        inkScaleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.updateInkScale() }
        inkScaleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.inkScaleDelay, execute: work)
    }

    /// How long the PDF scale must stay still before the ink is redrawn for it, in seconds.
    static let inkScaleDelay: TimeInterval = 0.15

    /// A zoom's ink redraw that waited for PencilKit to commit its stroke happens as soon as it has, before the next
    /// stroke can begin.
    private func inkScaleAfterCommit() {
        guard inkScaleWaitsForPencil, !pencilIsDown, inkFlights.isEmpty else { return }
        updateInkScale()
    }

    /// Draws every page's ink for the current PDF scale, or waits again while two fingers are still pinching, or
    /// while PencilKit holds a stroke. Internal so tests can apply a zoom without waiting.
    func updateInkScale() {
        inkScaleWork = nil
        if let scrollView = Self.firstScrollView(in: pdfView),
           scrollView.isZooming || [.began, .changed].contains(scrollView.pinchGestureRecognizer?.state) {
            scheduleInkScale()
            return
        }
        // EP115: re-fitting a canvas to a new zoom while PencilKit holds a stroke on it makes PencilKit throw the
        // stroke away. The first stroke written straight after a zoom was never committed, and came back from the
        // live pen only once its flight was given up, 3 s later. The redraw waits for PencilKit to commit, then
        // follows at once (`inkScaleAfterCommit`), with the retry as a backstop.
        guard !pencilIsDown, inkFlights.isEmpty else {
            inkScaleWaitsForPencil = true
            scheduleInkScale()
            return
        }
        inkScaleWaitsForPencil = false
        for pageView in pageViews.values { pageView.inkView.setPDFScale(pdfView.scaleFactor) }
        updateSharpInk()
    }

    // MARK: Sharp ink (EP254)

    /// The page moved on screen, or a page came on: the ink on screen is drawn sharp once it has been still for
    /// `inkScaleDelay`, where the zoom is past what the page's own ink is drawn for.
    private func scheduleSharpInk() {
        sharpInkDue = CACurrentMediaTime() + Self.inkScaleDelay
        guard !sharpInkScheduled, pdfView.scaleFactor > PageInkView.maximumInkScale else { return }
        sharpInkScheduled = true
        waitForSharpInk()
    }

    private func waitForSharpInk() {
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, sharpInkDue - CACurrentMediaTime())) { [weak self] in
            guard let self else { return }
            // Moved again since.
            guard CACurrentMediaTime() >= self.sharpInkDue else { return self.waitForSharpInk() }
            self.sharpInkScheduled = false
            self.updateSharpInk()
        }
    }

    /// Asks each page for the sharp ink of what it has on screen, or none. While the zoom itself is changing, the ink's
    /// own zoom settles first (`updateInkScale`).
    private func updateSharpInk() {
        guard inkScaleWork == nil else { return }
        for overlay in pageViews.values {
            let page = overlay.inkView
            page.showSharpInk(visible: page.convert(pdfView.bounds, from: pdfView), pdfScale: pdfView.scaleFactor)
        }
    }

    private func showLaserDot(at point: CGPoint) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        laserDot.removeAllAnimations()
        laserDot.opacity = 1
        laserDot.position = point
        laserDot.isHidden = false
        CATransaction.commit()
    }

    private func hideLaser(animated: Bool) {
        student.hideLaser()
        guard !laserDot.isHidden, laserDot.opacity > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if animated {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = laserDot.opacity
            fade.toValue = 0
            fade.duration = LaserDotStyle.fadeDuration
            laserDot.add(fade, forKey: "fade")
        }
        laserDot.opacity = 0
        laserDot.isHidden = !animated
        CATransaction.commit()
    }

    private static func makeLaserDot() -> CALayer {
        let dot = CALayer()
        LaserDotStyle.style(dot, diameter: LaserDotStyle.presenterDiameter)
        dot.zPosition = 10
        dot.isHidden = true
        return dot
    }

    /// Whether the iPad's laser dot is showing, for tests.
    var laserDotVisible: Bool { !laserDot.isHidden && laserDot.opacity > 0 }

    /// The visible rect and up to two pages under it, measured from the laid-out PDF view. Only geometry leaves here;
    /// the snapshot fetches the pages and ink from the session itself.
    private func presenterViewport() -> StudentViewport? {
        guard pdfView.window != nil, pdfView.bounds.width > 0, pdfView.bounds.height > 0 else { return nil }
        let layouts = pdfView.visiblePages.compactMap { page -> MirrorPageLayout? in
            let index = session.pdf.index(for: page)
            guard index != NSNotFound else { return nil }
            let crop = page.bounds(for: .cropBox)
            return MirrorPageLayout(pageIndex: index, viewRect: pdfView.convert(crop, from: page), pageSize: page.displayedSize)
        }
        return MirrorGeometry.viewport(viewBounds: pdfView.bounds, layouts: layouts)
    }
}

// MARK: - Straight lines: highlighter (EP-14) and pen draw and hold

extension PDFOverlayPageController {
    /// Every canvas gets a passive hold recogniser beside PencilKit's own; it
    /// only reports holds and never touches the ink path (design 6.4).
    private func makeHoldRecognizer() -> HoldRecognizer {
        let hold = HoldRecognizer()
        hold.onHold = { [weak self] hold in
            guard let self, !self.circleLassoPress(hold) else { return }
            self.holdPenLine(hold)
            self.updateHoldGuide(hold)
        }
        hold.onMove = { [weak self] in self?.updateHoldGuide($0) }
        hold.onEnd = { [weak self] _ in self?.holdGuide.removeFromSuperlayer() }
        return hold
    }

    private static func makeHoldGuide() -> CAShapeLayer {
        let guide = CAShapeLayer()
        guide.strokeColor = UIColor.emberAccent.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light)).cgColor
        guide.fillColor = nil
        guide.lineWidth = 1.5
        guide.lineCap = .round
        guide.lineDashPattern = [4, 4]
        return guide
    }

    /// While a held highlighter stroke that will snap is down ("Always straight" off), a dashed line shows where it
    /// will snap: from where it began to the (flattened) Pencil position. With "Always straight" on the highlighter
    /// shows no guide, as GoodNotes' "Draw in Straight Line" shows none: the stroke straightens on lift (EP71). The
    /// pen shows no guide either: a held pen line is drawn as the straight line itself, in its own ink (EP96).
    static func showsHoldGuide(tool: WorksheetTool, settings: ToolSettings, held: Bool, lineLike: Bool) -> Bool {
        switch tool {
        case .highlighter: !settings.highlighterAlwaysStraight && held && settings.straightHighlighter
        case .pen, .lasso, .eraser, .laser, .shape: false
        }
    }

    /// Whether the pen stroke `hold` tracks is held into a straight line: the pen's "Draw and hold" switch is on and
    /// the stroke was close to a line when the hold latched (`StrokeSnap.isLineLike`) and the hold made no shape of it
    /// (EP116: a clearly bowed line is a curve). A held letter or scribble stays as written.
    func isHeldPenLine(_ hold: HoldRecognizer) -> Bool {
        tools.current == .pen && hold.heldAtEnd && hold.lineLikeAtHold && hold.heldShape == nil && tools.settings.penDrawAndHold
    }

    /// Whether the pen stroke `hold` tracks is held into a clean shape (EP116): the pen's "Draw and hold" switch is
    /// on and the hold latched a shape (`heldPenShape`).
    func isHeldPenShape(_ hold: HoldRecognizer) -> Bool {
        tools.current == .pen && hold.heldAtEnd && hold.heldShape != nil && tools.settings.penDrawAndHold
    }

    /// Draw and hold, as GoodNotes (EP96, EP116): the moment the hold latches on a pen stroke, the stroke is drawn in
    /// its own ink as the clean shape it was drawn as (`heldPenShape`), or, close to a line, as a straight line from
    /// where it began to the Pencil. While the Pencil stays down the line's end follows it, and the shape turns and
    /// scales with it (`HeldShape`). The lift commits that line or shape. From here on the stroke is a line or a
    /// shape, never a scribble, so the scribble preview stops watching it.
    private func holdPenLine(_ hold: HoldRecognizer) {
        guard !readOnly, tools.current == .pen, hold.heldAtEnd, tools.settings.penDrawAndHold,
              let canvas = hold.view as? PKCanvasView,
              let page = canvases.first(where: { $0.value === canvas })?.key else { return }
        if let shape = heldPenShape(hold, page: page) {
            guard livePen.holdShape(page: page, shape) else { return }
            hold.heldShape = shape
        } else {
            guard isHeldPenLine(hold), livePen.holdStraight(page: page) else { return }
        }
        if scribblePreview?.page == page { clearScribblePreview() }
        showLivePen(page: page)
    }

    /// The clean shape the pen stroke being written on `page` is held into (EP116): what `ShapeRecognizer.heldShape`
    /// makes of the stroke so far. Nil for a line (drawn as the straight line), for a stroke that is no shape (kept
    /// as written), and for a closed loop round ink with "Circle to lasso" on, which still selects that ink.
    private func heldPenShape(_ hold: HoldRecognizer, page: Int) -> HeldShape? {
        guard let writing = livePen.writing, writing.page == page else { return nil }
        let points = writing.samples.map(\.location)
        guard let shape = ShapeRecognizer.heldShape(points, lineLike: hold.lineLikeAtHold) else { return nil }
        if shape.isClosed, tools.settings.circleToLasso, LassoGeometry.isClosedLoop(points),
           !LassoGeometry.selectedIndices(in: session.drawing(on: page), lasso: points).isEmpty { return nil }
        return HeldShape(shape: shape, samples: writing.samples)
    }

    private func updateHoldGuide(_ hold: HoldRecognizer) {
        // Read-only: a Pencil scrolling the page draws nothing, not even a guide.
        guard !readOnly, let canvas = hold.view, let start = hold.startLocation, let current = hold.currentLocation else {
            holdGuide.removeFromSuperlayer()
            return
        }
        guard Self.showsHoldGuide(tool: tools.current, settings: tools.settings, held: hold.isHeld,
                                  lineLike: hold.lineLikeAtHold) else {
            holdGuide.removeFromSuperlayer()
            return
        }
        let level: StrokeSnap.Level = tools.current == .highlighter ? .highlighter : .pen
        let line = StrokeSnap.straightLine(first: start, last: current, level: level) ?? (start, current)
        let path = UIBezierPath()
        path.move(to: line.start)
        path.addLine(to: line.end)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // In page space, so the guide is drawn and measured in page points like the hold itself.
        let space = (canvas as? PKCanvasView)?.pageSpace ?? canvas
        if holdGuide.superlayer !== space.layer {
            holdGuide.frame = space.bounds
            space.layer.addSublayer(holdGuide)
        }
        holdGuide.path = path.cgPath
        CATransaction.commit()
    }

    /// How far a Pencil may drift from where it touched down and still be a long-press, in points.
    static let pressSlop: CGFloat = 6

    /// A Pencil hold that has stayed where it touched down is a long-press:
    /// on the closed loop just lifted, it turns the loop into a selection.
    private func circleLassoPress(_ hold: HoldRecognizer) -> Bool {
        guard let canvas = hold.view as? PKCanvasView, let start = hold.startLocation, let current = hold.currentLocation,
              hypot(current.x - start.x, current.y - start.y) <= Self.pressSlop else { return false }
        guard circleLassoPress(on: canvas, at: start) else { return false }
        hold.consumeHold()
        return true
    }

    /// Circle to lasso, GoodNotes style: a Pencil long-press at `point` on a
    /// closed fountain-pen loop lifted moments ago selects the ink inside it.
    /// The press's own stroke is cancelled before PencilKit commits it, so it
    /// leaves no dot, and the loop goes as it does after a hold at its end.
    /// Returns whether it selected.
    @discardableResult
    func circleLassoPress(on canvas: PKCanvasView, at point: CGPoint) -> Bool {
        guard !readOnly, tools.current == .pen || tools.current == .highlighter,
              let page = canvases.first(where: { $0.value === canvas })?.key,
              let count = inkSelection.liftedLoopUnderPress(page: page, at: point) else { return false }
        let input = pencilInput(of: canvas)
        if input.drawingGestureRecognizer.isEnabled {
            // Toggling the recogniser cancels the stroke in flight, which PencilKit then discards.
            input.drawingGestureRecognizer.isEnabled = false
            input.drawingGestureRecognizer.isEnabled = true
        }
        liveStroke = nil
        student.cancelLiveStroke()
        clearScribblePreview()
        // The press's stroke is never committed, so it leaves the live pen too.
        livePen.cancel()
        inkFlights.cancelNewest(canvas: ObjectIdentifier(canvas))
        // The loop's own pen-feel swap lands first, so the loop is the page's newest stroke and its top undo step.
        landInkEdits()
        showLivePen(page: page)
        let undoManager = inkSelection.undoManagerOverride ?? canvas.undoManager
        return inkSelection.lassoNewestStroke(page: page, strokeCount: count, undoManager: undoManager)
    }

    static func holdRecognizer(on canvas: PKCanvasView) -> HoldRecognizer? {
        canvas.gestureRecognizers?.lazy.compactMap { $0 as? HoldRecognizer }.first
    }

    /// PencilKit's own selection, which a finger works on the page (EP108). A tap on a page with ink brought up its
    /// "Select All / Insert Space" menu, and a double tap, a press or a tap and drag selected ink. EmberPad selects
    /// with its own lasso and pastes from its own menu, and PencilKit's selection and "Insert Space" would move the
    /// page's ink outside both and outside EmberPad's undo. These are PencilKit's recognisers inside the canvas, by the
    /// names PencilKit gives them.
    ///
    /// EP117: the Pencil's side of PencilKit's selection goes too: its Pencil long-press, its own lasso pan and the
    /// drags and taps on a selection it made. They stayed on with every tool and cancel the touches they take, so a
    /// Pencil held still (draw and hold for a straight line is exactly that) could start PencilKit's selection, which
    /// then took the next Pencil touch from EmberPad's lasso: the lasso was cancelled and selected nothing. EmberPad's
    /// own hold (`HoldRecognizer`) and lasso (`LassoCaptureRecognizer`) do all of this instead.
    static let pencilKitSelectionRecognizers: Set<String> = [
        "com.apple.PencilKit.progressiveTaps", "com.apple.PencilKit.longPressToSelectToken",
        "com.apple.PencilKit.modifySelection",
        "com.apple.PencilKit.pencilLongPress", "com.apple.PencilKit.lasso", "com.apple.PencilKit.knobDrag",
        "com.apple.PencilKit.knobBrush", "com.apple.PencilKit.noOpTap",
    ]

    /// Turns PencilKit's own selection off on `canvas`, each time the input rules settle (every touch focuses its
    /// page first), so a recogniser PencilKit makes afresh is off before a finger reaches it.
    static func turnOffPencilKitSelection(on canvas: PKCanvasView) {
        var views = canvas.subviews
        while let view = views.popLast() {
            for recognizer in view.gestureRecognizers ?? []
            where recognizer.isEnabled && pencilKitSelectionRecognizers.contains(recognizer.name ?? "") {
                recognizer.isEnabled = false
            }
            views += view.subviews
        }
    }

    /// After PencilKit commits a stroke, swap it for a straight one when it
    /// is a line-like highlighter stroke with "Always straight" on, or a highlighter or
    /// pen stroke held still at its end with its draw-and-hold switch on; a pen
    /// stroke the hold made a clean shape becomes that shape (EP116). A held
    /// closed pen loop round ink is circle to lasso instead. The swap waits, queued,
    /// until PencilKit has committed every stroke it holds (EP94); the ink was
    /// already drawn, so nothing here can delay it. `strokes` is the page as
    /// PencilKit committed it. Returns whether the stroke is taken (a
    /// selection, a snap, or an undo or redo), so the pen's tip sharpness
    /// leaves it alone.
    @discardableResult
    private func straightenIfHeld(_ canvas: PKCanvasView, page: Int, previousCount: Int, strokes: [PKStroke]) -> Bool {
        guard let hold = Self.holdRecognizer(on: canvas) else { return false }
        let held = hold.heldAtEnd
        let newStroke = strokes.count == previousCount + 1 ? strokes.last : nil
        if !held, let stroke = newStroke {
            // Lifted without a hold: a closed loop can still be long-pressed into a selection.
            inkSelection.noteLiftedStroke(stroke, page: page, strokeCount: strokes.count)
        }
        guard held || hold.pencilStroke else { return false }
        let lineLike = hold.lineLikeAtHold
        let heldShape = held && isHeldPenShape(hold) ? hold.heldShape : nil
        // A hold or stroke applies to the one drawing change it ended, whatever that change was.
        hold.consumeHold()
        // Undo and redo bring strokes back exactly as they were.
        let undoManager = inkSelection.undoManagerOverride ?? canvas.undoManager
        if let undoManager, undoManager.isUndoing || undoManager.isRedoing { return true }
        if let heldShape, let stroke = newStroke, PenFeel.isPenInk(stroke.ink.inkType), stroke.mask == nil {
            // Held into a clean shape (EP116): it lands as the shape the live pen drew while the Pencil was down.
            enqueueInkEdit(page: page, index: strokes.count - 1, stroke: stroke,
                           kind: .held(fallback: heldShapeStroke(heldShape, for: stroke), actionName: heldShape.actionName))
            return true
        }
        if held, let stroke = newStroke, inkSelection.isLassoLoop(stroke) {
            // Circle to lasso (EP-29): the same wait for PencilKit's commit as the snap below.
            enqueueInkEdit(page: page, index: strokes.count - 1, stroke: stroke, kind: .keep(lasso: true))
            return true
        }
        guard let stroke = newStroke else { return false }
        let replacement = snapsStraight(stroke, held: held, lineLike: lineLike)
            ? StrokeSnap.straightened(stroke, level: stroke.ink.inkType == .marker ? .highlighter : .pen) : nil
        guard var straight = replacement else { return false }
        if PenFeel.isPenInk(straight.ink.inkType) {
            // A held pen line takes the same pen feel as the handwriting around it, in the same one swap.
            straight = PenFeel.reshaped(straight, settings: tools.settings.penFeel.unstabilised, toolWidth: tools.settings.penWidth,
                                        color: tools.settings.penColor) ?? straight
            // It lands as the line the live pen drew while the Pencil was down (EP96); this is only its fallback.
            enqueueInkEdit(page: page, index: strokes.count - 1, stroke: stroke,
                           kind: .held(fallback: straight, actionName: PendingInkEdit.straightLineActionName))
            return true
        }
        enqueueInkEdit(page: page, index: strokes.count - 1, stroke: stroke,
                       kind: .replace([straight], actionName: PendingInkEdit.straightLineActionName))
        return true
    }

    /// The held shape as the committed `stroke` ends, in the pen's ink, colour, width and feel: the fallback for when
    /// the live pen has no shape for the stroke.
    private func heldShapeStroke(_ shape: HeldShape, for stroke: PKStroke) -> PKStroke {
        let path = stroke.path
        let start = path.first?.timeOffset ?? 0
        let last = path.last.map { LiveInkSample(location: $0.location.applying(stroke.transform), time: $0.timeOffset) }
            ?? LiveInkSample(location: shape.anchor, time: 0)
        let settings = tools.settings
        return PenFeel.stroke(shape.points(to: last, startTime: start), color: settings.penColor,
                              settings: shape.feel(settings.penFeel), toolWidth: settings.penWidth, lifted: true,
                              creationDate: path.creationDate, randomSeed: stroke.randomSeed)
    }

    /// Whether a just-committed stroke becomes a straight line.
    /// `lineLike`: the stroke was close to a line when the hold latched.
    private func snapsStraight(_ stroke: PKStroke, held: Bool, lineLike: Bool) -> Bool {
        let settings = tools.settings
        switch stroke.ink.inkType {
        case .marker:
            guard tools.current == .highlighter else { return false }
            // "Always straight" is GoodNotes' "Draw in Straight Line" (EP71): only a stroke that already looks like a
            // line straightens. A stroke that doubles back, a scribble over a word or a second line stays as drawn.
            if settings.highlighterAlwaysStraight { return StrokeSnap.isLineLike(stroke) }
            return held && settings.straightHighlighter
        case .fountainPen, PenFeel.liveInkType:
            // Only a stroke already close to a line when held snaps straight; a held shape (EP116) is taken before
            // this, and a held letter or scribble stays as written.
            return tools.current == .pen && held && lineLike && settings.penDrawAndHold
        default:
            return false
        }
    }

    /// Replaces the newest stroke on `page` with `replacement` so that the
    /// stroke and its snap are one undo step: PencilKit's own undo action for
    /// the freehand stroke is popped first, then one action swaps between the
    /// page without the stroke and the page with the straight line. One undo
    /// removes the straight line; redo puts it back. The pen's tip sharpness
    /// uses the same swap under `actionName` "Ink". Does nothing if the
    /// page's drawing has moved on since the stroke was committed.
    func replaceNewestStroke(page: Int, strokeCount: Int, with replacement: PKStroke, undoManager: UndoManager?,
                             actionName: String = "Straight Line") {
        replaceNewestStroke(page: page, strokeCount: strokeCount, with: [replacement], undoManager: undoManager,
                            actionName: actionName)
    }

    /// The same swap with any number of strokes in the newest stroke's place, as a shape and its fill (EP64).
    func replaceNewestStroke(page: Int, strokeCount: Int, with replacements: [PKStroke], undoManager: UndoManager?,
                             actionName: String) {
        guard let canvas = canvases[page], canvas.drawing.strokes.count == strokeCount, strokeCount > 0, !replacements.isEmpty,
              undoManager?.isUndoing != true, undoManager?.isRedoing != true else { return }
        isReplacingStroke = true
        defer {
            isReplacingStroke = false
            session.update(canvas.drawing, page: page)
        }
        if let undoManager, undoManager.canUndo {
            undoManager.undo()
            guard canvas.drawing.strokes.count == strokeCount - 1 else {
                // The top undo step was not the freehand stroke: put it back and leave the ink as drawn.
                undoManager.redo()
                return
            }
        } else {
            canvas.drawing = PKDrawing(strokes: canvas.drawing.strokes.dropLast())
        }
        let before = canvas.drawing
        let after = PKDrawing(strokes: before.strokes + replacements)
        canvas.drawing = after
        if let undoManager {
            undoManager.beginUndoGrouping()
            registerDrawingSwap(on: undoManager, page: page, restoring: before, then: after)
            undoManager.setActionName(actionName)
            undoManager.endUndoGrouping()
        }
    }

    /// Registers an undo (or, while undoing, a redo) that sets `page` back to
    /// `restoring` and registers its own inverse.
    func registerDrawingSwap(on undoManager: UndoManager, page: Int, restoring: PKDrawing, then other: PKDrawing) {
        undoManager.registerUndo(withTarget: self) { controller in
            MainActor.assumeIsolated {
                controller.setDrawing(restoring, page: page)
                controller.registerDrawingSwap(on: undoManager, page: page, restoring: other, then: restoring)
            }
        }
    }

    /// Sets a page's drawing from EmberPad's own undo and redo, whether or
    /// not its canvas is still on screen.
    /// EP94: the undo step for `added`, strokes put on the end of `page`: undo takes them off again and redo puts
    /// them back. It holds only those strokes, where a swap of whole drawings (`registerDrawingSwap`) holds two
    /// copies of the page, which for every stroke written grew memory with the page's size.
    func registerInkAppend(on undoManager: UndoManager, page: Int, strokes added: [PKStroke]) {
        undoManager.registerUndo(withTarget: self) { controller in
            MainActor.assumeIsolated {
                let strokes = controller.currentDrawing(page: page).strokes
                controller.setDrawing(PKDrawing(strokes: InkEditReplay.removing(added, from: strokes)), page: page)
                controller.registerInkRemoval(on: undoManager, page: page, strokes: added)
            }
        }
    }

    /// The redo of `registerInkAppend`: puts `removed` back on the end of `page`.
    private func registerInkRemoval(on undoManager: UndoManager, page: Int, strokes removed: [PKStroke]) {
        undoManager.registerUndo(withTarget: self) { controller in
            MainActor.assumeIsolated {
                let strokes = controller.currentDrawing(page: page).strokes
                controller.setDrawing(PKDrawing(strokes: strokes + removed), page: page)
                controller.registerInkAppend(on: undoManager, page: page, strokes: removed)
            }
        }
    }

    /// The page's drawing as it is now: its canvas's while it is on screen, else the saved one.
    private func currentDrawing(page: Int) -> PKDrawing {
        canvases[page]?.drawing ?? session.drawing(on: page)
    }

    private func setDrawing(_ drawing: PKDrawing, page: Int) {
        inkSelection.pageDidChange(page)
        if let canvas = canvases[page] {
            if unlandedErase?.page == page { unlandedErase = nil }
            (canvas.superview as? PageInkView)?.pageDrawingReplaced(by: drawing)
            isReplacingStroke = true
            canvas.drawing = drawing
            isReplacingStroke = false
        } else {
            // A canvas counts its own changes (`canvasViewDrawingDidChange`).
            scribbleRevisions[page, default: 0] += 1
        }
        session.update(drawing, page: page)
    }
}

// MARK: - Whole-stroke eraser (EP99)

extension PDFOverlayPageController {
    /// How often a whole-stroke erase that had to wait for PencilKit to commit an earlier stroke looks again, in
    /// seconds; and the longest it waits after the lift (PencilKit gives up on a stroke within 3 s, `InkFlights`).
    static let wholeStrokeEraseRetry: TimeInterval = 0.05
    static let wholeStrokeEraseMaxWait: TimeInterval = 4

    /// Eraser pen-down on `canvas`, the focused page, with the whole-stroke eraser chosen: the circle chosen in the
    /// toolbar, at this zoom, is what the stroke erases with.
    func beginWholeStrokeErase(on canvas: PKCanvasView, page: Int) {
        finishWholeStrokeErase()
        guard !readOnly, canvas === activeCanvas, tools.current == .eraser,
              tools.settings.eraserMode == .wholeStroke else { return }
        let radius = WholeStrokeErase.radius(diameter: EraserPreview.diameter(for: tools.settings),
                                             pageScale: EraserPreview.pageScale(of: canvas.pageSpace, in: view))
        wholeStrokeErase = WholeStrokeEraseStroke(page: page, canvas: canvas, radius: radius,
                                                  highlighterOnly: tools.settings.eraseHighlighterOnly)
    }

    /// Eraser samples (PDF view coordinates) on the page whose ink space is `space`: every stroke the circle touches
    /// along them goes at once, as in GoodNotes.
    func sweepWholeStrokeErase(_ samples: [LiveInkSample], on space: UIView) {
        guard let erase = wholeStrokeErase, erase.canvas?.pageSpace === space else { return }
        erase.waiting.append(contentsOf: samples.map { space.convert($0.location, from: pdfView) })
        applyWholeStrokeErase(erase)
    }

    /// Takes what the waiting path touches off the page. EP94: never while PencilKit holds a stroke it has not
    /// committed (a pen stroke just before the eraser was chosen), as changing the page then makes PencilKit throw that
    /// stroke away; the path waits and is tested once PencilKit has committed it. Edits queued for earlier strokes
    /// land first, so they never land on a page this stroke has changed under them.
    private func applyWholeStrokeErase(_ erase: WholeStrokeEraseStroke) {
        guard wholeStrokeErase === erase, let canvas = erase.canvas, canvases[erase.page] === canvas,
              inkFlights.isEmpty, !isReplacingStroke else { return }
        landUnlandedErase()
        if !erase.hasRead {
            if hasPendingInk { landInkEdits() }
            erase.read(canvas.drawing)
        }
        // EP113: not while the page is still drawing ink that has just landed (the edits above, or a tool change's), as
        // PencilKit would draw the landed page after this one and a stroke erased would show again for a frame. The
        // path waits, tested again shortly or once the Pencil lifts.
        if !erase.waiting.isEmpty, (canvas.superview as? PageInkView)?.isDrawingLanding == true {
            if !erase.lifted, erase.retry == nil {
                let work = DispatchWorkItem { [weak self] in
                    MainActor.assumeIsolated {
                        erase.retry = nil
                        self?.applyWholeStrokeErase(erase)
                    }
                }
                erase.retry = work
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.wholeStrokeEraseRetry, execute: work)
            }
            return
        }
        if erase.sweepWaiting() {
            erase.unsent = true
            // EP216: patches over the page show what went at once, and the page keeps its drawing until the lift.
            let removed = erase.takeRemoved()
            if (canvas.superview as? PageInkView)?.patchErase(removed: removed, kept: erase.kept) != true {
                erase.unpatched = true
            }
        }
        sendWholeStrokeErase(erase)
    }

    /// EP193: the longest the page waits for PencilKit to draw an erase before it is given the next one.
    static let wholeStrokeEraseRenderPatience: CFTimeInterval = 0.5

    /// Gives the page what the erase has taken off it since it was last given a drawing. EP193: PencilKit redraws
    /// every tile that holds ink for each drawing it is given, however little changed, and a sweep finds a stroke to
    /// take on almost every sample: on an A3 page full of ink the iPad was given a drawing a frame and drew them one
    /// after another, so the ink went slowly, stroke by stroke, behind the Pencil. Now the page has one erase drawing
    /// to draw at a time: what the sweep takes until the tiles under the last one's strokes have been redrawn waits,
    /// and goes in one drawing then (checked each frame), or after `wholeStrokeEraseRenderPatience` at most. `now`
    /// (the lift, the end of the erase) gives it at once.
    ///
    /// EP216: while patches stand in for everything the erase has taken, the page is not given it until the lift: one
    /// full pass a sweep. Only what no patch could show goes this way before then.
    private func sendWholeStrokeErase(_ erase: WholeStrokeEraseStroke, now: Bool = false, drawing: PKDrawing? = nil) {
        guard erase.unsent else { return }
        if !now, !erase.unpatched {
            mirrorWholeStrokeErase(erase)
            return
        }
        let pageView = erase.canvas?.superview as? PageInkView
        if !now, let given = erase.given, CACurrentMediaTime() - given.at < Self.wholeStrokeEraseRenderPatience,
           pageView?.hasRedrawn(given.tiles) == false {
            if erase.sendCheck == nil {
                let work = DispatchWorkItem { [weak self, weak erase] in
                    MainActor.assumeIsolated {
                        guard let self, let erase else { return }
                        erase.sendCheck = nil
                        self.applyWholeStrokeErase(erase)
                    }
                }
                erase.sendCheck = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60, execute: work)
            }
            return
        }
        erase.sendCheck?.cancel()
        erase.sendCheck = nil
        erase.mirror?.cancel()
        erase.mirror = nil
        erase.unpatched = false
        let reach = erase.takeUnsent()
        erase.given = (CACurrentMediaTime(), pageView?.tileSeeds(over: reach) ?? [:])
        let tiles = pageView?.pageTiles()
        setWholeStrokeErasedDrawing(drawing ?? PKDrawing(strokes: erase.strokes), page: erase.page)
        if let pageView, let tiles { pageView.erasePatchesLanded(since: tiles, kept: erase.kept) }
    }

    /// EP216: the longest the session (the student view, the save) waits for what an erase has taken while the page
    /// keeps its drawing, in seconds.
    static let wholeStrokeEraseMirrorInterval: CFTimeInterval = 0.25

    /// EP216: gives the session what the erase has taken while patches show it on the page, at most every
    /// `wholeStrokeEraseMirrorInterval`, so the student view follows the sweep as it did. The page itself is given it
    /// at the lift.
    private func mirrorWholeStrokeErase(_ erase: WholeStrokeEraseStroke) {
        guard erase.mirror == nil else { return }
        let work = DispatchWorkItem { [weak self, weak erase] in
            MainActor.assumeIsolated {
                guard let self, let erase else { return }
                erase.mirror = nil
                guard self.wholeStrokeErase === erase, erase.unsent else { return }
                erase.mirroredAt = CACurrentMediaTime()
                self.session.update(PKDrawing(strokes: erase.strokes), page: erase.page)
            }
        }
        erase.mirror = work
        let wait = max(0, erase.mirroredAt + Self.wholeStrokeEraseMirrorInterval - CACurrentMediaTime())
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    private func setWholeStrokeErasedDrawing(_ drawing: PKDrawing, page: Int) {
        inkSelection.pageDidChange(page)
        if let canvas = canvases[page] {
            isReplacingStroke = true
            canvas.drawing = drawing
            isReplacingStroke = false
        }
        wholeStrokeEraseDrawingCount += 1
        session.update(drawing, page: page)
    }

    /// The Pencil lifted (or its touch was cancelled): the erase is one undo step, once any path still waiting has
    /// been tested.
    func liftWholeStrokeErase() {
        guard let erase = wholeStrokeErase else { return }
        erase.lifted = true
        let deadline = Date().addingTimeInterval(Self.wholeStrokeEraseMaxWait)
        func attempt() {
            guard wholeStrokeErase === erase else { return }
            applyWholeStrokeErase(erase)
            // EP193: the lift gives the page what the sweep took while it was drawing, without waiting for the draw.
            if erase.waiting.isEmpty, let canvas = erase.canvas, canvases[erase.page] === canvas, inkFlights.isEmpty,
               !isReplacingStroke {
                sendWholeStrokeErase(erase, now: true)
            }
            if erase.waiting.isEmpty || Date() >= deadline || erase.canvas == nil {
                finishWholeStrokeErase()
                tools.eraserLifted()
                return
            }
            let work = DispatchWorkItem { MainActor.assumeIsolated { attempt() } }
            erase.retry = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.wholeStrokeEraseRetry, execute: work)
        }
        attempt()
    }

    /// EP216: gives the page the drawing of an erase that ended while PencilKit held a stroke, once it holds none; or
    /// lets its patches go if the page has left.
    private func landUnlandedErase() {
        guard let erase = unlandedErase else { return }
        guard let canvas = erase.canvas, canvases[erase.page] === canvas else {
            unlandedErase = nil
            (erase.canvas?.superview as? PageInkView)?.dropErasePatches()
            return
        }
        guard inkFlights.isEmpty, !isReplacingStroke else { return }
        unlandedErase = nil
        let kept = Set(erase.strokes.map(InkStrokeID.init))
        let removed = Set((erase.before?.strokes ?? []).map(InkStrokeID.init)).subtracting(kept)
        let drawing = PKDrawing(strokes: canvas.drawing.strokes.filter { !removed.contains(InkStrokeID($0)) })
        sendWholeStrokeErase(erase, now: true, drawing: drawing)
    }

    private func scheduleUnlandedErase() {
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.unlandedErase != nil else { return }
                self.landUnlandedErase()
                if self.unlandedErase != nil { self.scheduleUnlandedErase() }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.wholeStrokeEraseRetry, execute: work)
    }

    /// EP216: a scribble's cut took the page's patches away mid-erase: what the erase has taken goes to the page the
    /// one-drawing-at-a-time way instead.
    func wholeStrokeEraseLostItsPatches(page: Int) {
        guard let erase = wholeStrokeErase, erase.page == page, erase.unsent else { return }
        erase.unpatched = true
        applyWholeStrokeErase(erase)
    }

    /// Ends the whole-stroke erase in progress, if any, registering what it erased as one undo step named "Erase".
    /// A path still waiting for PencilKit is dropped: the tool changed, the page left or the editor is closing.
    func finishWholeStrokeErase() {
        guard let erase = wholeStrokeErase else { return }
        // EP193: what the erase took and the page has not been given yet goes now, so the page saves all of it.
        if erase.unsent {
            if let canvas = erase.canvas, canvases[erase.page] === canvas, inkFlights.isEmpty, !isReplacingStroke {
                sendWholeStrokeErase(erase, now: true)
            } else if let canvas = erase.canvas, canvases[erase.page] === canvas {
                // EP216: PencilKit holds a stroke: the patches keep showing the erase until the page can be given it.
                unlandedErase = erase
                session.update(PKDrawing(strokes: erase.strokes), page: erase.page)
                scheduleUnlandedErase()
            } else {
                _ = erase.takeUnsent()
                (erase.canvas?.superview as? PageInkView)?.dropErasePatches()
                session.update(PKDrawing(strokes: erase.strokes), page: erase.page)
            }
        }
        wholeStrokeErase = nil
        erase.retry?.cancel()
        erase.sendCheck?.cancel()
        erase.sendCheck = nil
        erase.mirror?.cancel()
        erase.mirror = nil
        guard let before = erase.before, let canvas = erase.canvas, erase.strokes.count < before.strokes.count,
              let undoManager = inkSelection.undoManagerOverride ?? canvas.undoManager else { return }
        let after = PKDrawing(strokes: erase.strokes)
        undoManager.beginUndoGrouping()
        registerDrawingSwap(on: undoManager, page: erase.page, restoring: before, then: after)
        undoManager.setActionName("Erase")
        undoManager.endUndoGrouping()
    }
}

// MARK: - Ink edits wait for PencilKit (EP94)

/// Calls the controller on a display frame without the display link keeping the controller alive.
private final class InkFrameTarget: NSObject {
    weak var controller: PDFOverlayPageController?
    init(_ controller: PDFOverlayPageController) { self.controller = controller }
    @objc func frame(_ link: CADisplayLink) {
        MainActor.assumeIsolated {
            guard let controller else { return link.invalidate() }
            controller.inkLandingFrameDidFire(link)
        }
    }
}

extension PDFOverlayPageController {
    /// Whether a Pencil touch is on the glass. PencilKit has it from touch-down, before it reports beginning a stroke.
    var pencilIsDown: Bool {
        guard let touch = pencilTouch else { return false }
        return touch.phase != .ended && touch.phase != .cancelled
    }

    /// Whether a queued ink edit may change a page's drawing now: PencilKit holds no stroke it has not committed and
    /// no Pencil touch is down. Setting the drawing, or popping the undo stack, at any other moment makes PencilKit
    /// silently throw its stroke away: the ink that vanished in class (EP94). Nor while a drag on the selection holds
    /// its ink lifted off the page (EP126): the page then lacks the selected strokes, so edits addressed by index would
    /// miss; they land after the drop.
    var inkEditsMayLand: Bool {
        !pencilIsDown && inkFlights.isEmpty && highlighterErase == nil && !isReplacingStroke && !inkSelection.holdsLiftedInk
    }

    /// Whether any ink change is queued.
    var hasPendingInk: Bool {
        !pendingInkEdits.isEmpty || !recoveredInk.isEmpty || !clearInkPages.isEmpty || !capturedInkPages.isEmpty
    }

    /// Queues `kind` for the stroke PencilKit just committed at `index` on `page`, whose live pen copy, if PencilKit
    /// began it for a touch the pen drew, is `liveID`. It lands at the next safe moment (`scheduleInkLanding`).
    func enqueueInkEdit(page: Int, index: Int, stroke: PKStroke, kind: PendingInkEdit.Kind,
                        scribblePreview: ScribblePreview? = nil) {
        pendingInkEdits.append(PendingInkEdit(page: page, index: index, stroke: stroke, kind: kind,
                                              claimsLive: PenFeel.isPenInk(stroke.ink.inkType), liveID: committingLiveID,
                                              scribblePreview: scribblePreview))
        scheduleInkLanding()
    }

    /// EP98: on a slow device PencilKit can commit a stroke and then take it back off the page as it commits the
    /// next one, outside undo. Before this, the waiting edits stopped matching the page, so none landed (the strokes
    /// stayed in PencilKit's ink, each undo step taking nothing), and the stroke taken back was lost. Each waiting
    /// edit now follows its stroke to where it is on `strokes`, one whose stroke has gone is marked `dropped` to go
    /// back on the page when it lands, and a scribble's erase follows the strokes it erases. Returns how many of
    /// the page's saved strokes have gone. Only looks further when a waiting edit no longer matches its place.
    private func followTakenBackInk(page: Int, strokes: [PKStroke]) -> Int {
        let waiting = pendingInkEdits.indices.filter { pendingInkEdits[$0].page == page && !pendingInkEdits[$0].dropped }
        guard waiting.contains(where: { index in
            let edit = pendingInkEdits[index]
            return edit.index >= strokes.count || InkStrokeID(strokes[edit.index]) != InkStrokeID(edit.stroke)
        }) else { return 0 }
        var at: [InkStrokeID: Int] = [:]
        for (index, stroke) in strokes.enumerated() where at[InkStrokeID(stroke)] == nil { at[InkStrokeID(stroke)] = index }
        // A waiting pen stroke saved as its landing shape (EP156) is PencilKit's committed copy on the canvas.
        var committed: [InkStrokeID: InkStrokeID] = [:]
        for edit in pendingInkEdits where edit.page == page {
            if let landing = edit.landingPenStroke { committed[InkStrokeID(landing)] = InkStrokeID(edit.stroke) }
        }
        let before = session.drawing(on: page).strokes.map { committed[InkStrokeID($0)] ?? InkStrokeID($0) }
        for index in waiting {
            if let now = at[InkStrokeID(pendingInkEdits[index].stroke)] {
                pendingInkEdits[index].index = now
            } else {
                pendingInkEdits[index].dropped = true
            }
            if case .scribble(let erasing) = pendingInkEdits[index].kind {
                pendingInkEdits[index].kind = .scribble(erasing: erasing.compactMap { $0 < before.count ? at[before[$0]] : nil })
            }
        }
        return before.filter { at[$0] == nil }.count
    }

    /// The strokes of `dropped` edits PencilKit took back, as they go back on the page: with the pen feel or other
    /// change their edit makes, leaving out any PencilKit has put back on the page itself. A scribble leaves no ink.
    private func takenBackStrokes(_ dropped: [PendingInkEdit], missingFrom strokes: [PKStroke]) -> [PKStroke] {
        let onPage = Set(strokes.map(InkStrokeID.init))
        return dropped.filter { !onPage.contains(InkStrokeID($0.stroke)) }.flatMap { edit -> [PKStroke] in
            switch edit.kind {
            case .replace(let replacements, _) where !replacements.isEmpty: return replacements
            case .held(let fallback, _): return [fallback]
            case .scribble: return []
            case .penFeel, .replace, .keep: return [edit.stroke]
            }
        }
    }

    /// The drawing to save for `page`, from the canvas's `drawing`: PencilKit's clear copy of each stroke whose edit
    /// is still queued is saved visible, so the student view and the file never show a gap while it waits.
    ///
    /// EP156: a pen stroke whose landing shape is known (`PendingInkEdit.landingPenStroke`, the live pen's own
    /// fountain-pen stroke) is saved as that shape rather than the clear copy made visible. The student view and the
    /// Mac then show from the lift the stroke that lands at the pause, and the landing changes nothing they see: it
    /// used to send all the page's ink again, a blink on the projector and in the lesson recording.
    func savedDrawing(_ drawing: PKDrawing, strokes: [PKStroke], page: Int) -> PKDrawing {
        var saved = strokes
        var changed = false
        for edit in pendingInkEdits where edit.page == page && edit.index < saved.count {
            let stroke = saved[edit.index]
            guard PenFeel.isClearInk(stroke), InkStrokeID(stroke) == InkStrokeID(edit.stroke) else { continue }
            saved[edit.index] = edit.landingPenStroke ?? PenFeel.visible(stroke)
            changed = true
        }
        return changed ? PKDrawing(strokes: saved) : drawing
    }

    /// Saves again each page a waiting pen stroke's landing shape was worked out for since it was last saved
    /// (`pagesAwaitingPenStrokes`). When PencilKit commits a stroke before the live pen has seen its lift, the shape
    /// is known only from the lift on.
    private func saveLandingPenStrokes() {
        guard !savingDrawingChange, !pagesAwaitingPenStrokes.isEmpty else { return }
        let pages = pagesAwaitingPenStrokes
        pagesAwaitingPenStrokes = []
        for page in pages.sorted() {
            // A canvas off the screen lands its edits as saved; one under a highlighter erase saves its own merge.
            guard let canvas = canvases[page], highlighterErase?.canvas !== canvas else { continue }
            let drawing = inkDrawing(of: canvas)
            session.update(savedDrawing(drawing, strokes: drawing.strokes, page: page), page: page)
        }
    }

    /// PencilKit threw these strokes away: each one the pen drew, from a touch that was not cancelled, goes on the
    /// page from the live pen's copy, which stays drawn until it has.
    func recoverDiscarded(_ flights: [InkFlights.Flight]) {
        for flight in flights where flight.ended && !flight.cancelled {
            guard let liveID = flight.liveID,
                  let page = canvases.first(where: { ObjectIdentifier($0.value) == flight.canvas })?.key,
                  livePen.owe(id: liveID) else { continue }
            recoveredInk.append(RecoveredInk(page: page, liveID: liveID, began: flight.began, onCapture: flight.onCapture))
        }
        if !recoveredInk.isEmpty { scheduleInkLanding() }
    }

    /// Asks for the queued changes to land at the next safe moment: on a display frame once PencilKit's latest
    /// commit has settled, while it holds no stroke and the Pencil is up, and, for the pen's own swaps, once the
    /// writing has paused (`InkLandingTiming`). Meanwhile the live pen keeps drawing each waiting pen stroke.
    func scheduleInkLanding() {
        guard hasPendingInk else { return }
        claimLivePen(final: false)
        Self.inkWorkers.add(self)
        guard inkLandingFrame == nil else { return }
        let link = CADisplayLink(target: InkFrameTarget(self), selector: #selector(InkFrameTarget.frame(_:)))
        link.add(to: .main, forMode: .common)
        inkLandingFrame = link
    }

    /// A display frame: lands the queued changes if PencilKit's latest commit has settled by this frame.
    fileprivate func inkLandingFrameDidFire(_ link: CADisplayLink) {
        if inkLandingFrame(shownAt: link.timestamp) { link.invalidate() }
    }

    /// A display frame shown at `timestamp` (`CACurrentMediaTime` seconds): lands the queued changes, and returns true,
    /// if PencilKit's latest commit has settled by then. On the iPad the first frame after a commit can come a
    /// millisecond after it, just before the next quick stroke begins (EP123).
    @discardableResult
    func inkLandingFrame(shownAt timestamp: CFTimeInterval) -> Bool {
        guard inkTiming.frameIsClearOfCommit(timestamp) else { return false }
        inkLandingFrame?.invalidate()
        inkLandingFrame = nil
        // The landing-shape save lives in the landing frame, not in `scheduleInkLanding`: it stays out of PencilKit's
        // commit and flight-check chain, where the extra save slowed the handover of held-back strokes, and it runs
        // at most once per landing (it returns at once when no new shape waits).
        saveLandingPenStrokes()
        landInkEdits(force: false)
        return true
    }

    /// Stops waiting for a frame, a pause or a commit: the controller is leaving.
    func cancelInkLandingWaits() {
        inkLandingFrame?.invalidate()
        inkLandingFrame = nil
        inkPauseWait?.invalidate()
        inkPauseWait = nil
        inkFlightCheck?.cancel()
        inkFlightCheck = nil
    }

    /// Lands every queued ink change. `force` lands them even while PencilKit holds a stroke: only from an action that
    /// changes the drawing anyway (undo, a tool change, clearing the page, a page leaving the screen). Without it,
    /// nothing lands until PencilKit is idle and, unless a visible edit waits, the writing has paused.
    func landInkEdits(force: Bool = true) {
        if force { closeCommittedFlights() }
        guard hasPendingInk else { return }
        if !force {
            guard inkEditsMayLand else { return armInkFlightCheck() }
            if clearInkPages.isEmpty, !pendingInkEdits.contains(where: \.landsAtOnce) {
                let wait = inkTiming.pauseRemaining(at: CACurrentMediaTime(), waiting: pendingInkEdits.count)
                if wait > 0 { return armInkPause(wait) }
            }
        }
        // Landing at once: a drag holding the selection's ink lifted off the page puts the page back first (EP126).
        if inkSelection.holdsLiftedInk { inkSelection.dismiss() }
        claimLivePen(final: true)
        inkPauseWait?.invalidate()
        inkPauseWait = nil
        let edits = pendingInkEdits
        let recovered = recoveredInk
        let restore = clearInkPages
        let captured = capturedInkPages
        pendingInkEdits = []
        recoveredInk = []
        clearInkPages = []
        capturedInkPages = []
        // Each page landing now is saved as it lands.
        pagesAwaitingPenStrokes = []
        Self.inkWorkers.remove(self)
        let now = livePenClock()
        let pages = Set(edits.map(\.page)).union(recovered.map(\.page)).union(restore).union(captured)
        for page in pages.sorted() {
            let pageView = canvases[page]?.superview as? PageInkView
            // EP103: the page's tiles before the swap, so the live strokes it lands are handed over as it redraws them.
            let tiles = pageView?.pageTiles()
            land(edits.filter { $0.page == page }, recovered: recovered.filter { $0.page == page }, page: page,
                 restoringClearInk: restore.contains(page))
            // EP108: ink a scribble hid from its lift is erased now, or shows again. Before the handover, so a scribble
            // that stayed as ink is handed over from its own layer.
            if let pageView, pageView.hidesScribbledInk, let tiles, let canvas = canvases[page] {
                let scribbles = Set(edits.filter { $0.page == page }.flatMap { [$0.liveID, $0.scribblePreview?.liveID] }.compactMap { $0 })
                pageView.scribbledInkLanded(scribbles: scribbles, on: canvas.drawing.strokes, since: tiles)
            }
            var landed: [UInt64] = []
            for edit in edits where edit.page == page {
                guard let id = edit.liveID, livePen.stroke(id: id) != nil else { continue }
                // Every edit's strokes keep the committed stroke's creation date (EP113).
                livePen.landed(id: id, now: now, as: edit.stroke.path.creationDate)
                landed.append(id)
            }
            for item in recovered where item.page == page && livePen.stroke(id: item.liveID) != nil {
                livePen.landed(id: item.liveID, now: now, as: item.began)
                landed.append(item.liveID)
            }
            showLivePen(page: page)
            if let pageView, let tiles { pageView.handOver(landed, since: tiles) }
        }
        for edit in edits {
            if let preview = edit.scribblePreview, scribblePreview === preview { clearScribblePreview() }
        }
        scheduleLivePenExpiry()
    }

    /// EP252: the writer is about to change the ink. A stroke already on the page is not one PencilKit may have thrown
    /// away, though its flight is open still (it was committed in one change with others): once erased or undone it
    /// must not be put back.
    private func closeCommittedFlights() {
        let open = Set(inkFlights.flights.map(\.canvas))
        for canvas in canvases.values where open.contains(ObjectIdentifier(canvas)) {
            let created = inkStrokes(of: canvas).suffix(InkFlights.mostPenDowns).map(\.path.creationDate)
            recoverDiscarded(inkFlights.closeCommitted(canvas: ObjectIdentifier(canvas), created: created))
        }
    }

    /// Takes the live pen's stroke for every queued pen edit that has none yet, so it stays drawn until its edit
    /// lands, and works out the pen feel from it: the stroke drawn for the same touch, or else the oldest lifted one
    /// that starts where the committed stroke does. Until the edit lands (`final`), one not found yet is looked for
    /// again later, as the live pen may not have seen the lift; then the committed points take the pen feel.
    private func claimLivePen(final: Bool) {
        for index in pendingInkEdits.indices where pendingInkEdits[index].claimsLive {
            let edit = pendingInkEdits[index]
            let start = edit.stroke.path.first.map { $0.location.applying(edit.stroke.transform) }
            if !final, let bound = edit.liveID.flatMap(livePen.stroke(id:)), !bound.isLifted { continue }
            let live = edit.liveID.flatMap { livePen.claim(id: $0, startingNear: start) }
                ?? livePen.claim(page: edit.page, startingNear: start)
            guard live != nil || final else { continue }
            pendingInkEdits[index].claimsLive = false
            pendingInkEdits[index].liveID = live?.id
            if case .held(let fallback, let actionName) = edit.kind {
                // Exactly the line (EP96) or shape (EP116) drawn while the Pencil was down, with its end tip.
                let held = live.flatMap { $0.line == nil && $0.shape == nil
                    ? nil : $0.stroke(lifted: true, creationDate: edit.stroke.path.creationDate) }
                pendingInkEdits[index].kind = .replace([held ?? fallback], actionName: actionName)
                continue
            }
            guard case .penFeel(let settings, let toolWidth, let color) = edit.kind else { continue }
            let replacement = live?.stroke(lifted: true, creationDate: edit.stroke.path.creationDate)
                ?? PenFeel.reshaped(edit.stroke, settings: settings, toolWidth: toolWidth, color: color)
            pendingInkEdits[index].kind = replacement.map { .replace([$0], actionName: PendingInkEdit.inkActionName) }
                ?? .keep(lasso: false)
            if !final, pendingInkEdits[index].landingPenStroke != nil { pagesAwaitingPenStrokes.insert(edit.page) }
        }
        scheduleLivePenExpiry()
    }

    /// While edits wait for PencilKit, checks again every `InkFlights.checkInterval` of running time, and gives up on
    /// a flight PencilKit never commits, so edits can never wait for ever. One that was not cancelled was thrown away,
    /// and the live pen's copy of it goes on the page.
    private func armInkFlightCheck() {
        guard inkFlightCheck == nil else { return }
        inkFlightCheck = ResponsiveDeadline(after: InkFlights.checkInterval) { [weak self] in
            guard let self else { return }
            self.inkFlightCheck = nil
            if !self.pencilIsDown { self.recoverDiscarded(self.inkFlights.quietCheck()) }
            self.scheduleInkLanding()
            self.inkScaleAfterCommit()
            if !self.inkFlights.isEmpty {
                self.armInkFlightCheck()
                self.scheduleLivePenExpiry()
            }
        }
    }

    /// The pen's swaps wait out the rest of the pause in the writing, then ask for a frame again.
    private func armInkPause(_ wait: TimeInterval) {
        inkPauseWait?.invalidate()
        let timer = Timer(timeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.inkPauseWait = nil
                self.scheduleInkLanding()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        inkPauseWait = timer
    }

    /// Lands `edits` (all on `page`, in commit order) and `recovered` strokes in one drawing change. PencilKit's own
    /// undo steps for the strokes from the earliest edited one on are popped, checking each pop takes only strokes
    /// off the end of the page, and those strokes are put back in order, each with its edit and as its own undo step;
    /// the recovered strokes follow, one step each. If anything does not match (the page changed some other way), no edit
    /// is applied and the strokes are only made visible, so no ink is ever lost for a cosmetic edit. With
    /// `restoringClearInk` (an undo or redo brought strokes back), every stroke on the page is made visible too.
    private func land(_ edits: [PendingInkEdit], recovered lost: [RecoveredInk], page: Int, restoringClearInk: Bool) {
        guard let canvas = canvases[page] else {
            // The canvas left the screen: what is saved has every waiting stroke visible already (`savedDrawing`).
            let saved = session.drawing(on: page).strokes
            let recovered = recoveredStrokes(lost, missingFrom: saved, landing: edits.count)
                + takenBackStrokes(edits.filter(\.dropped), missingFrom: saved)
            if !recovered.isEmpty { session.update(PKDrawing(strokes: saved + recovered.map(PenFeel.visible)), page: page) }
            return
        }
        let pageView = canvas.superview as? PageInkView
        // EP217: the strokes waiting on the capture canvas follow the page canvas's, and all of them land now.
        let capture = pageView?.capture
        let captured = capture?.drawing.strokes ?? []
        let pageDrawing = canvas.drawing
        let pageStrokes = pageDrawing.strokes
        let drawing = captured.isEmpty ? pageDrawing : PKDrawing(strokes: pageStrokes + captured)
        let strokes = drawing.strokes
        let putBack = recoveredStrokes(lost, missingFrom: strokes, landing: edits.count)
        let lostOnCapture = missing(lost.filter(\.onCapture), from: strokes, landing: edits.count).map(\.began)
        if !lostOnCapture.isEmpty {
            recoveredFromCapture[page] = ((recoveredFromCapture[page] ?? []) + lostOnCapture)
                .suffix(Self.mostRecoveredFromCapture)
        }
        let recovered = putBack + takenBackStrokes(edits.filter(\.dropped), missingFrom: strokes)
        let edits = edits.filter { !$0.dropped }
        let undoManager = inkSelection.undoManagerOverride ?? canvas.undoManager
        var byIndex: [Int: PendingInkEdit.Kind] = [:]
        var matched = true
        for edit in edits {
            guard edit.index < strokes.count, byIndex[edit.index] == nil,
                  InkStrokeID(strokes[edit.index]) == InkStrokeID(edit.stroke) else { matched = false; break }
            byIndex[edit.index] = edit.kind
        }
        if !matched { byIndex = [:] }
        var start = byIndex.keys.min() ?? strokes.count
        if !captured.isEmpty { start = min(start, pageStrokes.count) }
        guard !byIndex.isEmpty || !recovered.isEmpty || !captured.isEmpty else {
            return showClearInk(on: canvas, page: page, strokes: strokes)
        }
        // Undo pops only a closed group, or the one PencilKit's commit opened this turn; never inside another's.
        guard undoManager?.isUndoing != true, undoManager?.isRedoing != true, (undoManager?.groupingLevel ?? 0) <= 1 else {
            // EP217: captured strokes still each get a step, but never as part of an undo or redo.
            let busy = undoManager?.isUndoing == true || undoManager?.isRedoing == true
            return showClearInk(on: canvas, page: page, strokes: strokes, captured: captured, ownSteps: busy ? nil : undoManager)
        }
        // EP217: PencilKit's steps for the captured strokes, kept apart from the page's history, are cleared without
        // being undone, so the capture canvas is never redrawn; each stroke gets a step of EmberPad's own below.
        if let capture, !captured.isEmpty { dropCaptureSteps(capture) }
        // The strokes' undo steps are replaced one for one. With none to pop (none was registered for them), the
        // edits apply straight to the drawing and register none either. A recovered stroke always has its own step.
        let mayPop = start < pageStrokes.count && undoManager?.canUndo == true
        let replacesSteps = mayPop || !captured.isEmpty
        var owed: [Int] = []
        // EP146: PencilKit owes a step that changes nothing for each stroke it threw away that goes back on the page
        // now. Those it has made already are among the steps popped or just below them, and are dropped, however many.
        // EP217: not for a stroke thrown away on the capture canvas, whose steps go with the canvas's own.
        let emptyStepsOwedBefore = emptyInkStepsOwed
        emptyInkStepsOwed += recoveredStrokes(lost.filter { !$0.onCapture }, missingFrom: strokes, landing: edits.count).count
        if let undoManager, mayPop {
            guard let popped = pop(undoManager, on: canvas, page: page, drawing: pageDrawing, from: pageStrokes, to: start) else {
                emptyInkStepsOwed = emptyStepsOwedBefore
                return showClearInk(on: canvas, page: page, strokes: strokes, captured: captured, ownSteps: undoManager)
            }
            start = popped.end
            owed = popped.owed
        }
        if let undoManager, mayPop || !recovered.isEmpty { dropEmptySteps(undoManager, on: canvas, page: page) }
        let replay = InkEditReplay.replay(strokes, from: start, edits: byIndex, recovered: recovered)
        let registered = replay.steps.count - recovered.count
        if let undoManager, replacesSteps || !recovered.isEmpty {
            // Several strokes landing in one turn are still one undo step each; grouping by event would merge them.
            let byEvent = undoManager.groupsByEvent
            if replay.steps.count > 1, undoManager.groupingLevel == 0 { undoManager.groupsByEvent = false }
            for (number, step) in replay.steps.enumerated() where replacesSteps || number >= registered {
                undoManager.beginUndoGrouping()
                switch step.change {
                case .append(let added):
                    registerInkAppend(on: undoManager, page: page, strokes: added)
                case .replaceAll(let before, let after):
                    registerDrawingSwap(on: undoManager, page: page, restoring: PKDrawing(strokes: before),
                                        then: PKDrawing(strokes: after))
                }
                undoManager.setActionName(step.actionName)
                undoManager.endUndoGrouping()
                ownInkStepNames.insert(step.actionName)
            }
            undoManager.groupsByEvent = byEvent
        }
        var after = PKDrawing(strokes: replay.strokes)
        if restoringClearInk || !matched, let restored = PenFeel.restoringClearInk(in: after) { after = restored }
        isReplacingStroke = true
        canvas.drawing = after
        isReplacingStroke = false
        // EP217: the captured strokes as they landed.
        let capturedDates = captured.map(\.path.creationDate)
        let fromCapture: (PKStroke) -> Bool = { stroke in
            capturedDates.contains { abs($0.timeIntervalSince(stroke.path.creationDate)) <= LivePenStrokes.sameCreation }
        }
        if mayPop, let pageView {
            // EP113: the strokes the pops took off and this set again, but those a live layer still draws. EP217: nor
            // those from the capture canvas, never on the page before, which that canvas shows until the page does.
            let live = edits.compactMap { edit in
                edit.liveID.flatMap { livePen.stroke(id: $0) } != nil ? edit.stroke.path.creationDate : nil
            }
            pageView.guardLanding(after.strokes.dropFirst(start).filter { stroke in
                !live.contains { abs($0.timeIntervalSince(stroke.path.creationDate)) <= LivePenStrokes.sameCreation }
                    && !fromCapture(stroke)
            })
        }
        if !captured.isEmpty, let pageView { retireCapture(on: pageView, captured: captured, landed: after.strokes.filter(fromCapture)) }
        inkSelection.pageDidChange(page)
        session.update(after, page: page)
        if replay.lassoNewest {
            inkSelection.lassoNewestStroke(page: page, strokeCount: after.strokes.count, undoManager: undoManager)
        }
        if let undoManager, mayPop || !putBack.isEmpty {
            // The strokes on the page now for those PencilKit had made no step for (the replay has one step per
            // stroke from `start`), with any still owed from an earlier landing on this page.
            let steps = owed.filter { $0 >= start && $0 - start < registered }.map { replay.steps[$0 - start] }
            let landed = steps.flatMap { step -> [PKStroke] in
                guard case .append(let added) = step.change else { return [] }
                return added
            }
            let stillOwed = lateInkSteps?.page == page ? lateInkSteps : nil
            // EP146: an empty step owed since an earlier landing was met by this one, or never comes; only those for
            // the strokes put back now are still watched for.
            // EP180: those no longer counted can still come, so the watch goes on for them.
            let forgotten = emptyInkStepsOwed > putBack.count
            emptyInkStepsOwed = min(emptyInkStepsOwed, putBack.count)
            expectLateInkSteps(page: page, strokes: (stillOwed?.strokes ?? []).union(landed.map(InkStrokeID.init)),
                               ownSteps: (stillOwed?.ownSteps ?? []).union(steps.map(\.actionName)),
                               mayStillCome: forgotten, undoManager: undoManager)
        }
    }

    /// Watches for the undo steps PencilKit still owes `strokes`, which have landed with steps of their own (EP98).
    /// PencilKit makes them within a few turns, or a little longer on a slow device; once PencilKit is idle again,
    /// each that takes back only those strokes, or nothing, is dropped (`undoStep`, `dropEmptySteps`). If more ink is
    /// waiting by then, that landing's pops drop it instead.
    /// EP107: the watch's plain wait ends after `lateInkStepWait` (EP168 extends it below), but the strokes are still
    /// remembered for the page's next landing. While the writing never pauses, landings come about 4 s apart (twice that on the CI runner), and a
    /// late step that arrived while the next strokes waited is met only by that landing. Forgotten by then, it was
    /// kept as a step that took a landed stroke back, and the landing's own change of the drawing left it a step that
    /// changes nothing: one tap of undo did nothing (122 steps for 120 strokes on CI).
    /// EP146: the watch is also for the steps that change nothing PencilKit still owes for strokes it threw away
    /// (`emptyInkStepsOwed`), which it can make after the landing that put them back. With no stroke owed a step
    /// there was no watch, and such a step stayed on top: the newest tap of undo did nothing (25 steps for 24
    /// brackets on CI).
    /// EP168: while PencilKit's run loop is starved it makes those steps only once it is free again, which can be
    /// well after `lateInkStepWait` (3.2 to 3.6 s after the landing with each turn 30 ms slower on the Simulator, and
    /// on a loaded CI runner at 6 ms). The watch had ended by then, so they stayed on top: up to 12 taps of undo in a
    /// row did nothing (132 steps for 120 strokes on CI). So past that wait the watch goes on while any is owed, until
    /// the page's next landing, but only for a step named as PencilKit names its ink steps, while every page is as the
    /// landing left it. Once anything else changes a page, or another step closes (a search field's typing shares
    /// the window's undo stack and changes no page), it ends: it never tries (undoes and redoes) a step for new ink,
    /// or takes one that is not ink.
    /// EP180: a landing stops counting the steps an earlier landing's put-back strokes are still owed (EP146), and
    /// with none counted the watch ended at its wait, or there was none: on a starved run loop PencilKit made two of
    /// them after the next landing, and they stayed on top (122 steps for 120 strokes on CI). The watch now goes on
    /// for them too, on the same terms, until the page's next landing. A drop the watch before it had queued then
    /// keeps the new watch on.
    private func expectLateInkSteps(page: Int, strokes: Set<InkStrokeID>, ownSteps: Set<String> = [],
                                    mayStillCome: Bool = false, undoManager: UndoManager) {
        if let observer = lateInkSteps?.observer { NotificationCenter.default.removeObserver(observer) }
        lateInkSteps = nil
        guard !strokes.isEmpty || emptyInkStepsOwed > 0 || mayStillCome else { return }
        let until = CACurrentMediaTime() + Self.lateInkStepWait
        let observer = NotificationCenter.default.addObserver(forName: .NSUndoManagerDidCloseUndoGroup, object: undoManager,
                                                              queue: nil) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, undoManager.groupingLevel == 0, !undoManager.isUndoing, !undoManager.isRedoing else { return }
                let inTime = CACurrentMediaTime() < until
                guard inTime || ((self.emptyInkStepsOwed > 0 || mayStillCome) && self.lateInkStepsPagesAreAsLeft
                                 && self.pencilKitStepNames.contains(undoManager.undoActionName)) else {
                    return self.stopWatchingForLateInkSteps()
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.inkEditsMayLand, !self.hasPendingInk, let canvas = self.canvases[page] else { return }
                    let asLeft = self.lateInkStepsPagesAreAsLeft
                    guard inTime || (asLeft && self.pencilKitStepNames.contains(undoManager.undoActionName)) else { return }
                    self.dropEmptySteps(undoManager, on: canvas, page: page)
                    // The drops' own changes leave the pages as the landing left them.
                    if asLeft { self.lateInkSteps?.revisions = self.scribbleRevisions }
                    // EP180: the watch now on, which a landing since may have set for steps that may still come.
                    if self.lateInkSteps?.strokes.isEmpty == true, self.emptyInkStepsOwed == 0,
                       self.lateInkSteps?.mayStillCome != true {
                        self.expectLateInkSteps(page: page, strokes: [], undoManager: undoManager)
                    }
                }
            }
        }
        // A stroke that landed with no edit, or again lower down, has an "Ink" step.
        lateInkSteps = LateInkSteps(page: page, strokes: strokes, ownSteps: ownSteps.union([PendingInkEdit.inkActionName]),
                                    observer: observer, revisions: scribbleRevisions, mayStillCome: mayStillCome)
    }

    /// Whether every page's drawing is as the latest landing, and the watch's own drops since, left it (EP168).
    private var lateInkStepsPagesAreAsLeft: Bool { lateInkSteps.map { $0.revisions == scribbleRevisions } ?? false }

    /// Ends the idle watch for PencilKit's late undo steps, still remembering the strokes they would take back, so the
    /// page's next landing drops each it meets (EP107).
    private func stopWatchingForLateInkSteps() {
        guard let observer = lateInkSteps?.observer else { return }
        NotificationCenter.default.removeObserver(observer)
        lateInkSteps?.observer = nil
    }

    /// How long after a landing the idle watch looks for PencilKit's late undo steps, in seconds. Past it the watch
    /// goes on only while steps are still owed (EP168).
    static let lateInkStepWait: CFTimeInterval = 3

    /// The live pen's copies of the `lost` strokes, leaving out any PencilKit did commit after all (a stroke on the
    /// page created when it began), so a stroke is never doubled. Each is dated by when it began, as PencilKit's own
    /// would be, so it is never taken for another stroke later. PencilKit commits a stroke late only among the newest:
    /// those `landing` now, the lost ones themselves, and a few before them.
    private func recoveredStrokes(_ lost: [RecoveredInk], missingFrom strokes: [PKStroke], landing: Int) -> [PKStroke] {
        missing(lost, from: strokes, landing: landing).compactMap {
            livePen.landingStroke(id: $0.liveID, creationDate: $0.began)
        }
    }

    /// Those of the `lost` strokes PencilKit has not committed after all (`recoveredStrokes`). EP252: a stroke on the
    /// page answers for one pen-down only, the nearest, so a lost stroke is not taken for a neighbour's that is there.
    private func missing(_ lost: [RecoveredInk], from strokes: [PKStroke], landing: Int) -> [RecoveredInk] {
        guard !lost.isEmpty else { return [] }
        let created = strokes.suffix(64 + landing + lost.count).map(\.path.creationDate)
        let there = Set(InkFlights.owners(of: created, among: inkFlights.penDowns + lost.map(\.began)).values)
        return lost.filter { !there.contains($0.began) }
    }

    /// Pops PencilKit's undo steps for `strokes[start...]`, newest first. Each must take strokes off the page and
    /// change nothing else. PencilKit makes the strokes it commits in one turn of the run loop one undo step, so a
    /// step can take several, and the last can reach below `start`. On a slow run loop PencilKit can also group a
    /// burst's strokes out of order, so a step can take strokes from either side of one a later step takes: the pops
    /// go on until the page is `strokes` up to where it now ends (EP98). A step that changes nothing is dropped
    /// (`undoStep`), and a stroke PencilKit gave no step of its own gets one from the replay. Returns where the page
    /// ends after the pops (at most `start`) and the indices of the strokes PencilKit has made no step for yet, or
    /// nil, with every pop put back, if a step changes the page any other way.
    private func pop(_ undoManager: UndoManager, on canvas: PKCanvasView, page: Int, drawing: PKDrawing,
                     from strokes: [PKStroke], to start: Int) -> (end: Int, owed: [Int])? {
        var popped = 0
        var current = drawing
        var end = strokes.count
        var inOrder = true
        // Each step for these strokes takes at least one off, and as many again may change nothing, with one more
        // for each stroke PencilKit threw away among them (EP146); past that, a pop would take older ink.
        let most = 2 * (strokes.count - start) + 4 + emptyInkStepsOwed
        defer { isReplacingStroke = false }
        while end > start || !inOrder {
            // Below `start` an "Ink" step is EmberPad's own, made when earlier strokes landed: PencilKit's steps for
            // these strokes are all above it. With none left, a stroke still in the way has no step yet (PencilKit
            // makes it late on a slow run loop): the page is `strokes` up to where they first differ, and the replay
            // gives each stroke from there its own step. PencilKit's late step is then dropped (`expectLateInkSteps`).
            guard undoManager.canUndo, end > start || undoManager.undoActionName != PendingInkEdit.inkActionName else {
                let now = current.strokes
                var same = 0
                while same < min(now.count, start), InkStrokeID(now[same]) == InkStrokeID(strokes[same]) { same += 1 }
                let left = Set(now[same...].map(InkStrokeID.init))
                return (same, (max(same, start)..<strokes.count).filter { left.contains(InkStrokeID(strokes[$0])) })
            }
            guard popped < most else { return putBack(popped, on: undoManager) }
            popped += 1
            let name = undoManager.undoActionName
            switch undoStep(undoManager, on: canvas, page: page, from: current, keepingLateStrokes: true) {
            case .empty:
                continue
            case .otherPage:
                return putBack(popped, on: undoManager)
            case .changed(let after):
                let now = after.strokes
                guard now.count < end else { return putBack(popped, on: undoManager) }
                // PencilKit's step for strokes it committed (EP168).
                if !ownInkStepNames.contains(name) { pencilKitStepNames.insert(name) }
                // Only strokes came off, so the page is `strokes` in order with some left out: it is `strokes` up
                // to where it ends once its last stroke is the one there.
                end = now.count
                current = after
                inOrder = now.isEmpty || InkStrokeID(now[end - 1]) == InkStrokeID(strokes[end - 1])
            }
        }
        return (end, [])
    }

    /// Redoes `popped` steps that were just undone; returns nil, for a landing that cannot replace them.
    private func putBack(_ popped: Int, on undoManager: UndoManager) -> (end: Int, owed: [Int])? {
        for _ in 0..<popped where undoManager.canRedo {
            isReplacingStroke = true
            undoManager.redo()
            isReplacingStroke = true
        }
        return nil
    }

    private enum UndoneStep {
        /// The step changed nothing on any page, or was PencilKit's late step for strokes that already have a step
        /// of their own (`lateInkSteps`), and the page is as it was.
        case empty
        /// It changed another page: the undo manager is the window's, shared by every page.
        case otherPage
        /// `canvas`'s drawing after it.
        case changed(PKDrawing)
    }

    /// Undoes the top step, `drawing` being `canvas`'s drawing (page `page`) before it (EP98). With
    /// `keepingLateStrokes` (a landing's pops), a step that takes strokes owed a late step together with others leaves
    /// those on the page and takes only the others (EP107). Leaves `isReplacingStroke` set for the caller to clear.
    private func undoStep(_ undoManager: UndoManager, on canvas: PKCanvasView, page: Int,
                          from drawing: PKDrawing, keepingLateStrokes: Bool = false) -> UndoneStep {
        // Every page's drawing counts its changes (`scribbleRevisions`), on screen or not.
        let others = scribbleRevisions.filter { $0.key != page }
        let late = lateInkSteps.flatMap { $0.ownSteps.contains(undoManager.undoActionName) ? nil : $0 }
        // Set again after the undo: an undo step of EmberPad's own clears it as it sets the drawing.
        isReplacingStroke = true
        undoManager.undo()
        isReplacingStroke = true
        guard scribbleRevisions.filter({ $0.key != page }) == others else { return .otherPage }
        let after = canvas.drawing
        if after.strokes.count == drawing.strokes.count && after == drawing {
            // EP146: one of the steps PencilKit owed for the strokes it threw away, if any is still owed.
            emptyInkStepsOwed = max(emptyInkStepsOwed - 1, 0)
            return .empty
        }
        if let late, late.page == page, after.strokes.count < drawing.strokes.count {
            let left = Set(after.strokes.map(InkStrokeID.init))
            let taken = drawing.strokes.map(InkStrokeID.init).filter { !left.contains($0) }
            if taken.count == drawing.strokes.count - after.strokes.count, late.strokes.isSuperset(of: taken) {
                // PencilKit's late step for strokes that landed with their own: the page goes back as it was.
                canvas.drawing = drawing
                lateInkSteps?.strokes.subtract(taken)
                return .empty
            }
            let lateTaken = taken.filter(late.strokes.contains)
            if keepingLateStrokes, taken.count == drawing.strokes.count - after.strokes.count, !lateTaken.isEmpty {
                // On a slow run loop PencilKit can make that late step in the next strokes' commit, one step for
                // both. The landed strokes keep their own steps and stay on the page; the step takes only the next
                // strokes, which the landing gives steps of their own. Taken whole, the landing gave the landed
                // strokes a second step, and their first then took nothing (122 steps for 120 strokes on CI).
                let others = Set(taken).subtracting(lateTaken)
                let kept = PKDrawing(strokes: drawing.strokes.filter { !others.contains(InkStrokeID($0)) })
                canvas.drawing = kept
                lateInkSteps?.strokes.subtract(lateTaken)
                return .changed(kept)
            }
        }
        return .changed(after)
    }

    /// Drops the steps just below a landing's that change nothing (EP98). PencilKit leaves one for a stroke it threw
    /// away, and on a slow run loop can make a stroke's step only after the stroke has landed (`lateInkSteps`).
    /// EmberPad's own ink steps are never empty, so one ends the search; any other step is tried, and put back if
    /// it changes anything.
    /// EP113: all of EmberPad's own steps, not only "Ink". Tried, a step is undone and redone, and PencilKit draws the
    /// page as it was in between: the straight highlight or the erase below a landing went, or came back, for a frame.
    /// A dropped step leaves no redo behind either.
    /// EP146: up to `mostEmptyStepsDropped`, and one more for each step PencilKit still owes for a stroke it threw
    /// away. With 8 at most whatever was owed, a landing that put 13 strokes back left 5 such steps, and one that put
    /// 50 back left 42: that many taps of undo in a row did nothing (122 steps for 120 strokes on CI).
    private func dropEmptySteps(_ undoManager: UndoManager, on canvas: PKCanvasView, page: Int) {
        let drawing = canvas.drawing
        let couldRedo = undoManager.canRedo
        var dropped = 0
        defer {
            isReplacingStroke = false
            if dropped > 0, !couldRedo { undoManager.emberClearRedo() }
        }
        for _ in 0..<Self.mostEmptyStepsDropped + emptyInkStepsOwed {
            guard undoManager.canUndo, !ownInkStepNames.contains(undoManager.undoActionName) else { return }
            guard case .empty = undoStep(undoManager, on: canvas, page: page, from: drawing) else {
                return _ = putBack(1, on: undoManager)
            }
            dropped += 1
        }
    }

    /// How many empty steps one landing drops below its own at most, besides those PencilKit owes for the strokes
    /// it threw away (`emptyInkStepsOwed`).
    static let mostEmptyStepsDropped = 8

    /// Makes PencilKit's clear copies of pen strokes on `page` visible in place, with no undo step. EP217: the
    /// strokes `captured` on the capture canvas, the last of `strokes`, go on the page canvas with them; with
    /// `ownSteps`, whose stack PencilKit's steps for them have already left (`dropCaptureSteps`), each with a step of
    /// its own there.
    private func showClearInk(on canvas: PKCanvasView, page: Int, strokes: [PKStroke], captured: [PKStroke] = [],
                              ownSteps undoManager: UndoManager? = nil) {
        let drawing = PKDrawing(strokes: strokes)
        guard let restored = PenFeel.restoringClearInk(in: drawing) ?? (captured.isEmpty ? nil : drawing) else { return }
        if let undoManager {
            let byEvent = undoManager.groupsByEvent
            if captured.count > 1, undoManager.groupingLevel == 0 { undoManager.groupsByEvent = false }
            for stroke in captured {
                undoManager.beginUndoGrouping()
                registerInkAppend(on: undoManager, page: page, strokes: [PenFeel.visible(stroke)])
                undoManager.setActionName(PendingInkEdit.inkActionName)
                undoManager.endUndoGrouping()
            }
            undoManager.groupsByEvent = byEvent
            if !captured.isEmpty { ownInkStepNames.insert(PendingInkEdit.inkActionName) }
        }
        isReplacingStroke = true
        canvas.drawing = restored
        isReplacingStroke = false
        if !captured.isEmpty, let pageView = canvas.superview as? PageInkView {
            retireCapture(on: pageView, captured: captured, landed: Array(restored.strokes.suffix(captured.count)))
        }
        if !captured.isEmpty { inkSelection.pageDidChange(page) }
        session.update(restored, page: page)
    }

    /// EP217: the `captured` strokes have landed on the page canvas, as `landed`. The capture canvas leaves as the
    /// page shows those of them it drew itself (a highlight, a shape: PencilKit's copy of a pen stroke is clear), and an
    /// empty one takes the Pencil.
    private func retireCapture(on pageView: PageInkView, captured: [PKStroke], landed: [PKStroke]) {
        let shownDates = captured.filter { !PenFeel.isClearInk($0) && $0.ink.color.cgColor.alpha > 0.01 }.map(\.path.creationDate)
        pageView.retireCapture(showing: landed.filter { stroke in
            shownDates.contains { abs($0.timeIntervalSince(stroke.path.creationDate)) <= LivePenStrokes.sameCreation }
        })
    }
}

// MARK: - Scribble to erase (EP82)

extension PDFOverlayPageController {
    /// After PencilKit commits a fountain-pen stroke the Pencil just drew, with "Scribble to erase" on: when the
    /// stroke is a scribble over ink (`ScribbleErase`), the strokes it goes through and the scribble itself go, as one
    /// undo step named "Scribble to Erase", once PencilKit has committed every stroke it holds, as the snaps (EP94).
    /// What goes is what the preview outlined as the Pencil lifted (EP90). The scribble's ink is never on the
    /// page: PencilKit's copy is clear and the live pen draws it until the page has drawn the erase. A scribble over
    /// no ink stays as drawn. `strokes` is the page as PencilKit committed it. Returns whether the stroke is taken.
    func eraseIfScribbled(_ canvas: PKCanvasView, page: Int, previousCount: Int, drawn: Bool, strokes: [PKStroke]) -> Bool {
        guard strokes.count == previousCount + 1, let scribble = strokes.last else { return false }
        // The live pen's stroke for this one, whose ink and erase may be hidden since its lift (EP108).
        let liveID = scribblePreview.flatMap { $0.page == page && $0.matches(scribble) ? $0.liveID : nil } ?? committingLiveID
        let undoManager = inkSelection.undoManagerOverride ?? canvas.undoManager
        // A stroke held into a straight line is a line (EP96), and one held into a shape a shape (EP116), however the
        // Pencil moved about while held.
        let heldLine = Self.holdRecognizer(on: canvas).map { isHeldPenLine($0) || isHeldPenShape($0) } ?? false
        guard drawn, !readOnly, tools.current == .pen, tools.settings.scribbleToErase, !heldLine,
              undoManager?.isUndoing != true, undoManager?.isRedoing != true,
              PenFeel.isPenInk(scribble.ink.inkType) else {
            if let preview = scribblePreview, preview.page == page, preview.matches(scribble) { clearScribblePreview() }
            pageInkView(page)?.showScribbledInk(scribble: liveID)
            return false
        }
        let base = Array(strokes.dropLast())
        let previewed = finishScribblePreview(page: page, scribble: scribble, base: base)
        let erased = previewed ?? ScribbleErase.erasedIndices(scribble: scribble, in: base)
        // Without its preview (a stroke after it began its own), what goes is hidden now instead.
        if previewed == nil {
            let strokes = erased.map { base[$0] }
            pageInkView(page)?.hideScribbledInk(strokes, scribble: liveID, liveStrokes: liveStrokes(drawing: strokes, page: page))
            wholeStrokeEraseLostItsPatches(page: page)
        }
        guard !erased.isEmpty else { return false }
        // The stroke is the scribble's, whatever a hold at its end would have made of it.
        Self.holdRecognizer(on: canvas)?.consumeHold()
        enqueueInkEdit(page: page, index: strokes.count - 1, stroke: scribble, kind: .scribble(erasing: erased),
                       scribblePreview: scribblePreview)
        return true
    }

    /// Takes the newest stroke on `page` (the scribble) and the strokes at `indices` off the page as one undo step:
    /// PencilKit's own undo action for the scribble is popped first, then one action swaps between the page before
    /// the scribble and the page after the erase, so undo brings the erased ink back without the scribble and redo
    /// erases it again. Does nothing if the page has moved on since the scribble was committed, or the top undo step
    /// is not the scribble; the scribble then stays as ink.
    @discardableResult
    func eraseScribble(page: Int, strokeCount: Int, erasing indices: [Int], undoManager: UndoManager?) -> Bool {
        guard let canvas = canvases[page], canvas.drawing.strokes.count == strokeCount, strokeCount > 0,
              undoManager?.isUndoing != true, undoManager?.isRedoing != true else { return false }
        isReplacingStroke = true
        defer { isReplacingStroke = false }
        if let undoManager, undoManager.canUndo {
            undoManager.undo()
            guard canvas.drawing.strokes.count == strokeCount - 1 else {
                // The top undo step was not the scribble: put it back and leave the ink as drawn.
                undoManager.redo()
                return false
            }
        } else {
            canvas.drawing = PKDrawing(strokes: canvas.drawing.strokes.dropLast())
        }
        let before = canvas.drawing
        let erased = Set(indices)
        let after = PKDrawing(strokes: before.strokes.indices.filter { !erased.contains($0) }.map { before.strokes[$0] })
        canvas.drawing = after
        inkSelection.pageDidChange(page)
        session.update(after, page: page)
        if let undoManager {
            undoManager.beginUndoGrouping()
            registerDrawingSwap(on: undoManager, page: page, restoring: before, then: after)
            undoManager.setActionName("Scribble to Erase")
            undoManager.endUndoGrouping()
        }
        return true
    }
}

// MARK: - Shape tool (EP64)

extension PDFOverlayPageController {
    /// After PencilKit commits a Shape tool stroke, swaps it, as one undo step named for the shape, for the clean
    /// shape it was drawn as (`ShapeRecognizer`): snapped to the page's other shapes when Snap to Other Shapes is on,
    /// with its fill under it when Fill Color is on and the shape is closed. The swap waits a turn of the run loop,
    /// as the straight-line snap does, so PencilKit closes its undo group first. A stroke that is no shape stays as
    /// drawn. Returns whether the stroke is taken (a shape, or an undo or redo), which it always is once seen here.
    @discardableResult
    func makeShapeIfDrawn(_ canvas: PKCanvasView, page: Int, previousCount: Int, strokes: [PKStroke]? = nil) -> Bool {
        guard let hold = Self.holdRecognizer(on: canvas) else { return false }
        let drawn = hold.pencilStroke
        // A stroke applies to the one drawing change it ended, whatever that change was.
        hold.consumeHold()
        guard drawn, !readOnly else { return false }
        // Undo and redo bring strokes back exactly as they were.
        let undoManager = inkSelection.undoManagerOverride ?? canvas.undoManager
        if let undoManager, undoManager.isUndoing || undoManager.isRedoing { return true }
        let committed = strokes ?? canvas.drawing.strokes
        guard committed.count == previousCount + 1, let stroke = committed.last,
              stroke.ink.inkType == ShapeInk.inkType, stroke.mask == nil,
              var shape = ShapeRecognizer.recognize(stroke.path.map { $0.location.applying(stroke.transform) }) else { return false }
        let settings = tools.settings
        if settings.shapeSnap { shape = shape.snapped(to: ShapeInk.snapTargets(in: committed.dropLast())) }
        let replacements = ShapeInk.strokes(for: shape, color: stroke.ink.color, penWidth: settings.penWidth,
                                            fill: settings.shapeFill, creationDate: stroke.path.creationDate,
                                            randomSeed: stroke.randomSeed)
        enqueueInkEdit(page: page, index: committed.count - 1, stroke: stroke,
                       kind: .replace(replacements, actionName: shape.kind.title))
        return true
    }
}

// MARK: - Eraser Phase 4

/// One eraser stroke under "Erase highlighter only": the page as it was at pen-down and the view that shows the
/// set-aside ink while the canvas holds only highlighter strokes.
@MainActor
final class HighlighterEraseStroke {
    let canvas: PKCanvasView
    let page: Int
    let before: PKDrawing
    let inkLayer: PKCanvasView
    let undoManager: UndoManager?
    var changed = false
    /// PencilKit started erasing with this stroke, so its end puts the ink back (`canvasViewDidEndUsingTool`).
    var toolBegan = false
    /// The Pencil lifted; the ink goes back once PencilKit's partial eraser commits, or `pendingFinish` runs.
    var lifted = false
    var pendingFinish: ResponsiveDeadline?
    /// Where the eraser went while down, in page points, and how far either side of that it erases (EP79).
    var sweep: [CGPoint] = []
    var reach: CGFloat = 0

    init(canvas: PKCanvasView, page: Int, before: PKDrawing, inkLayer: PKCanvasView, undoManager: UndoManager?) {
        self.canvas = canvas; self.page = page; self.before = before; self.inkLayer = inkLayer; self.undoManager = undoManager
    }
}

extension PDFOverlayPageController {
    /// Pen-down with the eraser and "Erase highlighter only" on: every non-highlighter stroke leaves the canvas for a
    /// passive layer above it, so PencilKit's eraser can reach only highlighter strokes and the pen ink never flickers.
    /// Undo registration is held off until lift, when the whole erase becomes one step of EmberPad's own. Called from
    /// the eraser's touch-down, before PencilKit begins erasing; a swap after that cancels PencilKit's eraser (EP71).
    func beginHighlighterErase(on canvas: PKCanvasView, undoManager: UndoManager?) {
        guard highlighterErase == nil, tools.current == .eraser, tools.settings.eraseHighlighterOnly,
              let page = canvases.first(where: { $0.value === canvas })?.key else { return }
        let before = session.drawing(on: page)
        let ink = HighlighterOnlyErase.protectedInk(in: before)
        guard !ink.strokes.isEmpty else { return }
        let layer = PKCanvasView(frame: canvas.bounds)
        Self.styleCanvas(layer)
        layer.isUserInteractionEnabled = false
        layer.isScrollEnabled = false
        layer.drawingGestureRecognizer.isEnabled = false
        layer.drawing = ink
        if let pageView = canvas.superview as? PageInkView {
            // Drawn at the canvas's zoom, so the set-aside ink stays as sharp as the ink it stands in for.
            pageView.addSetAsideInk(layer)
        } else {
            layer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            canvas.addSubview(layer)
        }
        undoManager?.disableUndoRegistration()
        highlighterErase = HighlighterEraseStroke(canvas: canvas, page: page, before: before, inkLayer: layer, undoManager: undoManager)
        isReplacingStroke = true
        canvas.drawing = HighlighterOnlyErase.highlighters(in: canvas.drawing)
        isReplacingStroke = false
    }

    /// Lift: the set-aside ink goes back in its place and, if anything was erased, the stroke is one undo step.
    func finishHighlighterErase() {
        guard let erase = highlighterErase else { return }
        highlighterErase = nil
        erase.pendingFinish?.cancel()
        let merged = erase.changed ? HighlighterOnlyErase.merge(before: erase.before, erased: erase.canvas.drawing) : erase.before
        isReplacingStroke = true
        erase.canvas.drawing = merged
        isReplacingStroke = false
        if let pageView = erase.canvas.superview as? PageInkView, erase.inkLayer.superview === erase.canvas {
            pageView.removeSetAsideInk(erase.inkLayer)
        } else {
            erase.inkLayer.removeFromSuperview()
        }
        session.update(merged, page: erase.page)
        guard let undoManager = erase.undoManager else { return }
        undoManager.enableUndoRegistration()
        guard erase.changed else { return }
        undoManager.beginUndoGrouping()
        registerDrawingSwap(on: undoManager, page: erase.page, restoring: erase.before, then: merged)
        undoManager.setActionName("Erase")
        undoManager.endUndoGrouping()
        scheduleInkLanding()
    }

    /// How often a confirmed Clear Page that has to wait for PencilKit looks again, in seconds; and the longest it
    /// waits (PencilKit gives up on a stroke within 3 s, `InkFlights`).
    static let clearPageRetry: TimeInterval = 0.05
    static let clearPageMaxWait: TimeInterval = 4

    /// Clear Page, as in GoodNotes: removes all the ink on a page (pen writing, highlighter and shapes, which are all
    /// strokes) as one undo step named "Clear Page", keeping the page and its PDF. `page` is zero-based; without it,
    /// the focused page, as the eraser's own Clear Page clears. The cleared page saves like any other ink change.
    ///
    /// EP120: never while PencilKit still holds a stroke it has not committed (a Pencil touch is down, or a stroke
    /// just written has not landed): setting the page then would make PencilKit throw that stroke away outside the
    /// undo step, so undo could not bring it back. The clear waits until the stroke is on the page, then takes it
    /// with the rest. Nothing is cleared unless the undo step can be recorded.
    func clearPage(_ page: Int? = nil, undoManager: UndoManager? = nil) {
        pendingClearPage?.cancel()
        pendingClearPage = nil
        guard !readOnly, !session.isRetired else { return }
        let target = page ?? activeCanvas.flatMap { canvas in canvases.first(where: { $0.value === canvas })?.key }
            ?? currentPage
        guard session.page(at: target) != nil else { return }
        let deadline = Date().addingTimeInterval(Self.clearPageMaxWait)
        func attempt() {
            pendingClearPage = nil
            guard !readOnly, !session.isRetired else { return }
            if pencilIsDown || !inkFlights.isEmpty || isReplacingStroke, Date() < deadline {
                let work = DispatchWorkItem { MainActor.assumeIsolated { attempt() } }
                pendingClearPage = work
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.clearPageRetry, execute: work)
                return
            }
            finishWholeStrokeErase()
            landInkEdits()
            finishHighlighterErase()
            clearPageNow(target, undoManager: undoManager)
        }
        attempt()
    }

    /// More › Clear Page, once the teacher confirms: page `index`, the page in view the confirmation named.
    func clearInk(onPage index: Int) { clearPage(index) }

    /// EP159: More › Clear All Ink, a reset to the original paper for reteaching: removes all the ink on every page of
    /// the worksheet (pen writing, highlighter and shapes, which are all strokes), PDF pages and added pages alike, as
    /// one undo step named "Clear All Ink". Every page and its paper stay, and the view stays where it is, as after
    /// Clear Page. It waits for a stroke PencilKit is still committing exactly as Clear Page does, and each cleared
    /// page saves like any other ink change. Nothing is cleared unless the undo step can be recorded.
    func clearAllInk(undoManager: UndoManager? = nil) { clearAllInk(undoManager: undoManager, evenReadOnly: false) }

    /// `evenReadOnly` clears in read-only mode too: the lesson's end asked for it (EP177), not a tap on the pages.
    func clearAllInk(undoManager: UndoManager?, evenReadOnly: Bool) {
        pendingClearPage?.cancel()
        pendingClearPage = nil
        guard !readOnly || evenReadOnly, !session.isRetired else { return }
        let deadline = Date().addingTimeInterval(Self.clearPageMaxWait)
        func attempt() {
            pendingClearPage = nil
            guard !readOnly || evenReadOnly, !session.isRetired else { return }
            if pencilIsDown || !inkFlights.isEmpty || isReplacingStroke, Date() < deadline {
                let work = DispatchWorkItem { MainActor.assumeIsolated { attempt() } }
                pendingClearPage = work
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.clearPageRetry, execute: work)
                return
            }
            finishWholeStrokeErase()
            landInkEdits()
            finishHighlighterErase()
            clearAllInkNow(undoManager: undoManager)
        }
        attempt()
    }

    private func clearAllInkNow(undoManager: UndoManager?) {
        let inked = session.pages.pages.indices.compactMap { page -> (page: Int, before: PKDrawing)? in
            let before = session.drawing(on: page)
            return before.strokes.isEmpty ? nil : (page, before)
        }
        guard !inked.isEmpty,
              let undoManager = undoManager ?? inkSelection.undoManagerOverride ?? activeCanvas?.undoManager
                ?? canvases[currentPage]?.undoManager ?? canvases.values.lazy.compactMap(\.undoManager).first,
              !undoManager.isUndoing, !undoManager.isRedoing else { return }
        let empty = PKDrawing()
        for page in inked { setDrawing(empty, page: page.page) }
        undoManager.beginUndoGrouping()
        for page in inked { registerDrawingSwap(on: undoManager, page: page.page, restoring: page.before, then: empty) }
        undoManager.setActionName("Clear All Ink")
        undoManager.endUndoGrouping()
    }

    private func clearPageNow(_ page: Int, undoManager: UndoManager?) {
        let before = session.drawing(on: page)
        guard !before.strokes.isEmpty,
              let undoManager = undoManager ?? inkSelection.undoManagerOverride ?? canvases[page]?.undoManager
                ?? activeCanvas?.undoManager,
              !undoManager.isUndoing, !undoManager.isRedoing else { return }
        let empty = PKDrawing()
        setDrawing(empty, page: page)
        undoManager.beginUndoGrouping()
        registerDrawingSwap(on: undoManager, page: page, restoring: before, then: empty)
        undoManager.setActionName("Clear Page")
        undoManager.endUndoGrouping()
    }
}

/// Select only the touched page's drawing recognizer using public APIs.
final class PageHitTestPDFView: PDFView {
    var visibleCanvases: [PKCanvasView] = []
    /// The Pencil touched this page: focus it.
    var onCanvasFocus: ((PKCanvasView) -> Void)?
    /// A touch, of a kind not yet known, is landing on this page: ready it for the Pencil (EP151).
    var onCanvasArm: ((PKCanvasView) -> Void)?
    /// A finger touched down, so the page `onCanvasArm` readied need not stay ready (EP151).
    var onFingerDown: (() -> Void)?

    func canvas(at point: CGPoint) -> PKCanvasView? {
        visibleCanvases.first(where: { $0.pageSpace.bounds.contains($0.pageSpace.convert(point, from: self)) })
    }

    @discardableResult
    func focusCanvas(at point: CGPoint) -> PKCanvasView? {
        guard let canvas = canvas(at: point) else { return nil }
        onCanvasFocus?(canvas)
        return canvas
    }

    /// EP151: UIKit hit-tests a new touch before saying what it is (the event's `allTouches` is still empty here)
    /// and gathers the recognisers the touch will reach straight after. So the page under every touch is readied
    /// for the Pencil here, cheaply, and focused only once the window reports that the touch is the Pencil
    /// (`touchesWillBeDelivered`). Focusing it here, for a finger too, held up the start of every scroll that began
    /// on a page other than the focused one.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if event?.type == .touches, let canvas = canvas(at: point) { onCanvasArm?(canvas) }
        return super.hitTest(point, with: event)
    }

    /// Called by the window for every touches event before UIKit hands it to any recogniser or view (EP151). A
    /// Pencil touching down focuses the page under it, so the stroke's recognisers find it focused, as hit testing
    /// used to; a finger touching down leaves the focus where it is.
    static func touchesWillBeDelivered(_ event: UIEvent) {
        guard event.type == .touches, let touches = event.allTouches else { return }
        for touch in touches where touch.phase == .began {
            guard let pdfView = enclosingPDFView(of: touch.view) else { continue }
            if touch.type == .pencil { pdfView.focusCanvas(at: touch.location(in: pdfView)) }
            else { pdfView.onFingerDown?() }
        }
    }

    private static func enclosingPDFView(of view: UIView?) -> PageHitTestPDFView? {
        var view = view
        while let current = view {
            if let pdfView = current as? PageHitTestPDFView { return pdfView }
            view = current.superview
        }
        return nil
    }
}

/// The main window (EP151). It tells a worksheet what kind of touch is landing before UIKit hands the touch to any
/// recogniser, because hit testing, where the worksheet first sees the touch, cannot tell a finger from the Pencil.
final class EmberWindow: UIWindow {
    override func sendEvent(_ event: UIEvent) {
        PageHitTestPDFView.touchesWillBeDelivered(event)
        super.sendEvent(event)
    }
}

extension PDFPage {
    /// The crop box size as displayed, with width and height swapped for pages rotated a quarter turn.
    var displayedSize: CGSize {
        let size = bounds(for: .cropBox).size
        return rotation % 180 == 0 ? size : CGSize(width: size.height, height: size.width)
    }
}

/// Drives `checkPageSettled` while a scroll's page change waits (EP151). A link whose controller has gone stops itself.
@MainActor
private final class PageSettleTicker: NSObject {
    private weak var controller: PDFOverlayPageController?
    init(_ controller: PDFOverlayPageController) { self.controller = controller }
    @objc func tick(_ link: CADisplayLink) {
        guard let controller else { return link.invalidate() }
        controller.checkPageSettled()
    }
}

/// Holds the controller weakly for the trail's display link, which retains its target until invalidated.
@MainActor
private final class LaserTrailTicker: NSObject {
    private weak var controller: PDFOverlayPageController?
    init(_ controller: PDFOverlayPageController) { self.controller = controller }
    /// A link whose controller has gone stops itself.
    @objc func tick(_ link: CADisplayLink) {
        guard let controller else { return link.invalidate() }
        controller.tickLaserTrail()
    }
}



// MARK: - EP177: one of the two copies the editor flips between

extension PDFOverlayPageController {
    /// EP177: makes this the copy the canvas shows, or puts it under the one that is. Under, it takes no touch, Pencil,
    /// tool or first responder and publishes nothing to the class, with every stroke and ink change it held landed
    /// first; it stays laid out and drawn, so flipping to it shows its pages at once. Shown again, it takes the tool
    /// row, focuses its page and publishes it to the class.
    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        if active { focusMode?.show(self) }
        guard isViewLoaded else { return }
        if active {
            claimTools()
            pencilInteraction.isEnabled = !readOnly
            apply(tools.pencilTool)
            if let canvas = canvases[currentPage] ?? activeCanvas { focus(canvas, takingFirstResponderLater: true) }
            else {
                studentPage = currentPage
                publishPage()
            }
            onPageChange?(currentPage)
        } else {
            if pageSettlePending { settlePageChange(focusing: false) }
            finishWholeStrokeErase()
            landInkEdits()
            finishHighlighterErase()
            inkSelection.dismiss()
            liveStroke = nil
            livePen.cancel()
            clearScribblePreview()
            hideLaser(animated: false)
            clearLaserTrail()
            hideEraserCircle()
            holdGuide.removeFromSuperlayer()
            pencilInteraction.isEnabled = false
            // EP190: one turn later than the copy taking over, whose page takes first responder a turn after its
            // `setActive(true)`. That moves first responder straight across, and this finds nothing left to give up.
            // Giving it up first made UIKit hand it to the screen and walk every view for focus twice, the flip's
            // longest piece of main-thread work.
            if let canvas = activeCanvas, canvas.isFirstResponder {
                DispatchQueue.main.async { [weak self] in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, !self.isActive, canvas.isFirstResponder else { return }
                        canvas.resignFirstResponder()
                    }
                }
            }
            saveReadingPosition()
        }
    }

    /// EP177: the page in view, its PDF page (nil for a page added in Ember Slate) and the zoom relative to the notes fit.
    var flipPlace: CopyFlipPlace? {
        guard isViewLoaded, session.pdf.page(at: currentPage) != nil else { return nil }
        let entry = session.page(at: currentPage)
        return CopyFlipPlace(page: currentPage, pdfPage: entry?.isOriginal == false ? nil : TeacherCopyAnswerPage.pdfPage(for: entry),
                             zoom: notesFit.map { Double(pdfView.scaleFactor / $0) })
    }

    /// EP177: the index of the page printed from PDF page `pdfPage`, if this copy has one.
    func pageIndex(ofPDFPage pdfPage: Int) -> Int? {
        session.pages.pages.firstIndex { $0.isOriginal && $0.pdfPage == pdfPage }
    }

    /// EP177: zooms to `zoom` relative to the notes fit, keeping the top of the view where it is, and then shows page
    /// `index` from its top, unless it is already the page in view: then it stays exactly where it is.
    func land(onPage index: Int?, zoom: Double?) {
        loadViewIfNeeded()
        // The copy underneath may not have laid out yet: its fit and page frames must exist before it moves.
        view.layoutIfNeeded()
        if let zoom, let fit = notesFit, fit > 0 {
            let scale = min(max(fit * CGFloat(zoom), pdfView.minScaleFactor), pdfView.maxScaleFactor)
            if abs(scale / pdfView.scaleFactor - 1) > ReadingPosition.zoomTolerance { zoomKeepingTop(to: scale) }
        }
        if let index, index != currentPage, session.pdf.page(at: index) != nil { goToPage(index) }
        // A place put now must not be undone by the remembered one this copy would restore as it first appears.
        positionRestored = true
        startPage = nil
    }

    /// EP177: the lesson's end asked for this copy's ink to go (`LessonInkPrompt`): every page's ink is removed as one
    /// undo step, as Clear All Ink does, read-only or not.
    func clearInkForLessonEnd() {
        clearAllInk(undoManager: ownUndoManager, evenReadOnly: true)
    }
}
