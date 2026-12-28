import UIKit
import PDFKit
import PencilKit
import SwiftUI
import EmberSyncKit

/// Present on Mac (EP93): streams what the student view shows to the paired Ember Companion, over the same
/// TLS-PSK sync link as library sync, peer-to-peer Wi-Fi included, so it needs no Wi-Fi network and no cable. Nothing
/// is sent, and no connection is made, until the teacher turns it on.
///
/// What is sent comes only from `StudentDisplayModel`: a Teacher copy reaches it only as `.teacherCopyPrivate`, which
/// carries no page, paper or ink, unless the teacher flips the worksheet to it (EP177), when its pages and ink go marked
/// `role == .teacher`. The display link reads the model once a frame and `PresentSender` encodes and sends
/// the difference off the main thread, so the canvas never waits for the radio.
///
/// Lesson recording (EP129): when the Mac's Companion records lessons (protocol version 5), the same link carries the
/// teacher's Start lesson and End lesson to it, the open document's name and role for the lesson's record, and back
/// from it the recording's status, which the iPad shows. The Mac records; nothing is recorded on the iPad.
///
/// Freezing the class view (EP152): while `StudentDisplayModel` holds a frozen picture, that picture is what is read
/// and sent, so nothing the teacher does meanwhile reaches the Mac, which keeps showing (and recording) the frozen
/// frame. Lesson commands still go. On unfreeze the next update is a whole snapshot, which the Mac shows at once, as a
/// cut, rather than moving smoothly from the frozen frame. A dropped link, the iPad leaving the screen, and Present
/// turning on or off all unfreeze.
///
/// Turning itself off (EP172), so an iPad forgotten after a lesson does not keep presenting and drain its battery: when
/// the teacher closes the presentation in Ember Companion the Mac says so and Present turns off at once; and, unless the
/// Mac is recording a lesson, Present turns off when the Mac cannot be reached for `autoStopAfter` while EmberPad is on
/// screen, or when the iPad comes back from being locked (or EmberPad from the background) after at least that long.
/// Each says why in the status line under the Present control.
@MainActor
final class PresentController: ObservableObject {
    /// The small light by the Present control.
    enum Light: Equatable {
        case off
        /// Looking for the Mac, or connecting for the first time.
        case connecting
        case connected
        /// The link dropped; it is coming back by itself.
        case reconnecting
        /// The Mac's Ember Companion is too old to present.
        case unsupported
        /// This iPad has not been paired with a Mac.
        case notPaired
        /// EP172: Present turned itself off: the teacher closed the presentation on the Mac.
        case endedOnMac
        /// EP172: Present turned itself off: the Mac could not be reached for `autoStopAfter`.
        case macUnreachable
        /// EP172: Present turned itself off: the iPad was locked, or EmberPad away, for `autoStopAfter` or longer.
        case stoppedWhileLocked

        var title: String {
            switch self {
            case .off: "Not presenting"
            case .connecting: "Connecting to your Mac…"
            case .connected: "Presenting on your Mac"
            case .reconnecting: "Reconnecting to your Mac…"
            case .unsupported: "Update Ember Companion on your Mac to present"
            case .notPaired: "Pair this iPad with your Mac first"
            case .endedOnMac: "Presentation ended on your Mac"
            case .macUnreachable: "Stopped presenting: your Mac could not be reached"
            case .stoppedWhileLocked: "Stopped presenting while the iPad was locked"
            }
        }

        /// Green when connected, amber while (re)connecting, none otherwise.
        var dotColor: Color? {
            switch self {
            case .connected: Theme.ok
            case .connecting, .reconnecting: Theme.warn
            case .off, .unsupported, .notPaired, .endedOnMac, .macUnreachable, .stoppedWhileLocked: nil
            }
        }
    }

    @Published private(set) var isOn = false {
        didSet { if isOn != oldValue { onRunningChange?() } }
    }
    @Published private(set) var light = Light.off
    /// Called when Present turns on or off (EP130: the class goes back to the Student copy).
    var onRunningChange: (() -> Void)?
    /// The Mac's lesson recording, as it last said; nil until a Companion that records answers.
    @Published private(set) var lesson: PresentLessonStatus?
    /// The Mac on this link records lessons (protocol version 5). False for an older Companion.
    @Published private(set) var macRecords = false
    /// Start or End lesson, sent and not yet acted on by the Mac. It goes again on a new link until the Mac's status
    /// names it, or `commandTimeout` passes.
    @Published private(set) var pendingLesson: PresentLessonCommand?
    /// The Mac did not answer a Start or End lesson.
    @Published var lessonProblem: String?
    /// Turning Present off was asked while the Mac records: the teacher chooses whether the lesson ends too.
    @Published var confirmingStop = false
    static let commandTimeout: TimeInterval = 10
    /// EP172: Present turns itself off once the Mac has been out of reach this long while EmberPad is on screen, or
    /// when EmberPad comes back after being locked or away this long; never while the Mac records a lesson.
    static let autoStopAfter: TimeInterval = 120
    /// The clock `autoStopAfter` is measured by, in seconds. It keeps counting while the iPad sleeps, which
    /// `CACurrentMediaTime` does not, so a locked iPad's time asleep counts. Tests replace it.
    var now: () -> TimeInterval = PresentController.awakeOrAsleepNow
    nonisolated static func awakeOrAsleepNow() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    }
    /// Since when the light has said connecting or reconnecting, while EmberPad is on screen.
    private var unreachableSince: TimeInterval?
    /// When EmberPad left the screen while presenting.
    private var backgroundedAt: TimeInterval?
    /// Bumped by every `start`, so a late word from an earlier link never stops a later one.
    private var run = 0
    private var pendingSince: TimeInterval = 0
    private var lastStart: UUID?
    /// Supplies the pairing; nil when this iPad is not paired.
    var credential: () throws -> PairingCredential? = { nil }
    /// Opens one connection to the Mac; tests replace it with an in-process transport.
    var connect: (@Sendable (PairingCredential, Int) async throws -> any WireTransport) = { credential, attempt in
        try await LibrarySyncConnector.connectForPresent(credential, attempt: attempt)
    }

    /// Times every Pencil sample from the student view to the Mac's presented frame (EP148), for a Present turned on
    /// after it is set. Nil in the app, always: nothing is timed, and no update asks the Mac to report. Only the
    /// device latency test sets one (`scripts/device-present-latency.sh`).
    var latencyProbe: PresentLatencyProbe?

    private let student: StudentDisplayModel
    private let paper = PresentPaperCache()
    private let ink = PresentInkCache()
    private var sender: PresentSender?
    private var displayLink: CADisplayLink?
    private var suspended = false
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var suspendWork: Task<Void, Never>?
    /// The class view was frozen at the last frame (EP152), so an unfreeze is noticed at the next one.
    private var sentFrozen = false

    private var memoryWarning: NSObjectProtocol?

    init(student: StudentDisplayModel) {
        self.student = student
        // EP160: under memory pressure keep only the paper of the pages just shown; the rest is made again if shown.
        memoryWarning = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.trimCaches() }
        }
    }

    deinit {
        if let memoryWarning { NotificationCenter.default.removeObserver(memoryWarning) }
    }

    /// Lets go of what can be made again (EP160): the paper of pages not shown just now.
    func trimCaches() {
        paper.trim(keeping: PresentPaperCache.keptUnderPressure)
    }

    /// How many pages' paper is kept, for tests.
    var paperCount: Int { paper.count }

    /// The bytes and frames sent on the current link, for Device checks and tests.
    var stats: PresentLink.Stats? { sender?.link.stats }

    /// The Present switch. Turning it off while the Mac records asks first (`confirmingStop`).
    func setOn(_ on: Bool) {
        if on { return start() }
        if isRecordingLesson { confirmingStop = true } else { stop() }
    }

    func start() {
        guard !isOn else { return }
        guard let credential = (try? credential()) ?? nil else {
            light = .notPaired
            return
        }
        let connect = self.connect
        let probe = latencyProbe
        run += 1
        let run = self.run
        student.onLiveSamples = probe.map { probe in
            { strokes in for stroke in strokes { probe.sampled(stroke: stroke.id, count: stroke.count) } }
        }
        let sender = PresentSender(connect: { attempt in try await connect(credential, attempt) }, probe: probe,
                                   onState: { [weak self] state in
                                       Task { @MainActor in self?.linkChanged(state) }
                                   },
                                   onLesson: { [weak self] status in
                                       Task { @MainActor in self?.lessonChanged(status) }
                                   },
                                   onEnded: { [weak self] in
                                       Task { @MainActor in self?.endedOnMac(run: run) }
                                   })
        self.sender = sender
        // EP152: a presentation never starts frozen.
        student.unfreezeClassView()
        sentFrozen = false
        isOn = true
        light = .connecting
        suspended = false
        unreachableSince = now()
        backgroundedAt = nil
        sender.start()
        startTicking()
    }

    func stop() {
        guard isOn else { return }
        student.unfreezeClassView()
        isOn = false
        light = .off
        lesson = nil
        onLessonAbandoned?()
        macRecords = false
        pendingLesson = nil
        confirmingStop = false
        unreachableSince = nil
        backgroundedAt = nil
        stopTicking()
        suspendWork?.cancel()
        suspendWork = nil
        endBackgroundTask()
        student.onLiveSamples = nil
        let sender = self.sender
        self.sender = nil
        paper.removeAll()
        ink.removeAll()
        Task { await sender?.stop(now: CACurrentMediaTime()) }
    }

    // MARK: Turning itself off (EP172)

    /// The teacher closed the presentation in Ember Companion. Whether or not the Mac records a lesson: the Mac keeps
    /// its recording as it does whenever the iPad stops presenting.
    private func endedOnMac(run: Int) {
        guard isOn, run == self.run else { return }
        stop()
        light = .endedOnMac
    }

    /// The Mac has been out of reach for `autoStopAfter` while EmberPad was on screen: stop, unless it records a lesson.
    private func stopIfUnreachable() {
        guard isOn, !suspended, !isRecordingLesson, let since = unreachableSince, now() - since >= Self.autoStopAfter else { return }
        stop()
        light = .macUnreachable
    }

    // MARK: Lock and background

    /// The iPad was locked or EmberPad left the screen. The student view is Paused by then (the main scene resigned
    /// active), so one more frame tells the Mac to show Paused; then the link closes quietly, without saying Present
    /// stopped, and the Mac keeps Paused up with its light on reconnecting. iPadOS would suspend the connection a few
    /// seconds later anyway.
    func enteredBackground() {
        guard isOn, !suspended else { return }
        if backgroundedAt == nil { backgroundedAt = now() }
        // EP152: the link closes, so the class view unfreezes and the Mac is sent Paused as before.
        student.unfreezeClassView()
        tick()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Present on Mac") { [weak self] in
            self?.endBackgroundTask()
        }
        let sender = self.sender
        suspendWork = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            self?.suspended = true
            self?.stopTicking()
            await sender?.link.stop()
            self?.endBackgroundTask()
        }
    }

    /// Back on screen: reconnect at once, and the Mac catches up from a fresh snapshot. After `autoStopAfter` or
    /// longer away, Present is off instead (EP172), unless the Mac was recording a lesson when the link closed.
    func becameActive() {
        suspendWork?.cancel()
        suspendWork = nil
        endBackgroundTask()
        guard isOn else { return }
        let away = backgroundedAt.map { now() - $0 }
        backgroundedAt = nil
        if suspended {
            if let away, away >= Self.autoStopAfter, !isRecordingLesson {
                stop()
                light = .stoppedWhileLocked
                return
            }
            suspended = false
            light = .reconnecting
            // Time away does not count toward the Mac being out of reach: that clock starts again now.
            unreachableSince = now()
            sender?.start()
        }
        startTicking()
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: Link

    private func linkChanged(_ state: PresentLink.State) {
        guard isOn else { return }
        // EP152: a link that drops unfreezes the class view; the new link's snapshot shows the iPad as it is then.
        if state == .reconnecting || state == .unsupported || (state == .off && suspended) { student.unfreezeClassView() }
        switch state {
        case .connecting, .reconnecting:
            light = state == .connecting ? .connecting : .reconnecting
            if unreachableSince == nil { unreachableSince = now() }
        case .connected:
            light = .connected
            unreachableSince = nil
            macRecords = sender?.link.supportsLesson ?? false
        case .off: light = suspended ? .reconnecting : light
        case .unsupported:
            // An older Companion: nothing more is tried. Sync with it is unaffected.
            stop()
            light = .unsupported
        }
    }

    // MARK: Frames

    private func startTicking() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: PresentTicker(self), selector: #selector(PresentTicker.tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopTicking() {
        displayLink?.invalidate()
        displayLink = nil
    }

    /// One display frame: hands the sender what the student view shows now. Cheap when nothing changed.
    func tick() {
        stopIfUnreachable()
        guard let sender else { return }
        let now = CACurrentMediaTime()
        if pendingLesson != nil, now - pendingSince > Self.commandTimeout {
            pendingLesson = nil
            lessonProblem = "Your Mac did not answer. Check Ember Companion on the Mac."
        }
        // EP152: just unfrozen, so the Mac cuts straight to the iPad as it is now, with nothing moved through on the way.
        let frozen = student.isFrozen
        if sentFrozen, !frozen { sender.snapshotNext() }
        sentFrozen = frozen
        sender.tick(now: now) { input() }
    }

    /// What the student view shows now (the frozen picture while the class view is frozen, EP152), with paper and ink
    /// for each shown page. A page whose paper is still being prepared is left out until it is ready, a frame or two
    /// later. To a Mac that records lessons it also names the shown picture's document and carries a pending Start or
    /// End lesson, which goes even while frozen.
    func input() -> PresentInput {
        let picture = student.shown
        var input = Self.input(from: picture, paper: paper, ink: ink)
        // When the shown frame was captured, on the clock `tick` runs by (EP141).
        input.time = picture.contentTime
        if sender?.link.supportsLesson == true {
            input.document = picture.openDocument
            input.lessonCommand = pendingLesson
        }
        return input
    }

    // MARK: Lesson recording (EP129)

    var isRecordingLesson: Bool { lesson?.state == .recording }

    /// The Mac answered this iPad's Start lesson that the BOYA microphone is not connected: ask the teacher.
    var asksForMicChoice: Bool {
        lesson?.state == .needsMicChoice && lesson?.handledCommand == lastStart && pendingLesson == nil
    }

    func startLesson() { sendLesson(.start) }
    func startLessonWithBuiltInMic() { sendLesson(.startWithBuiltInMic) }
    func endLesson() { sendLesson(.end) }

    private func sendLesson(_ action: PresentLessonCommand.Action) {
        guard isOn, macRecords else { return }
        let command = PresentLessonCommand(action: action)
        if action != .end { lastStart = command.id }
        lessonProblem = nil
        pendingLesson = command
        pendingSince = CACurrentMediaTime()
        tick()
    }

    /// End lesson, then stop presenting once the Mac has ended it (or after a few seconds without an answer).
    func endLessonAndStop() async {
        endLesson()
        let id = pendingLesson?.id
        let deadline = Date().addingTimeInterval(3)
        while id != nil, pendingLesson?.id == id, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        stop()
    }

    /// EP177: told when the Mac starts (true) or ends (false) recording a lesson, whether the teacher started or ended
    /// it here or in Ember Companion.
    var onLessonRecording: ((Bool) -> Void)?
    /// Told when the presentation stops, so a lesson still recording on the Mac is not asked about later.
    var onLessonAbandoned: (() -> Void)?

    private func lessonChanged(_ status: PresentLessonStatus) {
        guard isOn else { return }
        macRecords = true
        let wasRecording = isRecordingLesson
        lesson = status
        if wasRecording != isRecordingLesson { onLessonRecording?(isRecordingLesson) }
        if let pending = pendingLesson, status.handledCommand == pending.id {
            pendingLesson = nil
            // A Start the Mac could not carry out (microphone access off, say) is said at once, not only in the menu.
            if pending.action != .end, status.state == .failed, let message = status.message { lessonProblem = message }
        }
    }

    static func input(from student: StudentDisplayModel, paper: PresentPaperCache, ink: PresentInkCache) -> PresentInput {
        input(from: student.shown, paper: paper, ink: ink)
    }

    static func input(from student: StudentPicture, paper: PresentPaperCache, ink: PresentInkCache) -> PresentInput {
        // EP142: the strokes in progress come beside the view, so a frame never copies or compares a whole stroke.
        let (view, strokes) = student.presentedParts
        // Only a shown page has paper and ink: a Student page, or a Teacher copy page the worksheet was flipped to
        // (EP177), each under its own session. Paused, the library and the private placeholder have none.
        guard case .page = view.screen, !student.paused, let snapshot = student.snapshot,
              let framed = snapshot.framed(student.framing) else { return PresentInput(view: view) }
        var pages: [Int: (ref: PresentPageRef, asset: @Sendable () -> PresentAsset?)] = [:]
        var drawings: [Int: PresentInkInput] = [:]
        for slice in framed.slices {
            if let ready = paper.paper(for: slice.page, homeworkMarks: slice.homeworkMarks) {
                let asset = ready.asset
                pages[slice.pageIndex] = (PresentPageRef(pageIndex: slice.pageIndex, asset: asset.hash, size: ready.size),
                                          { @Sendable in asset })
            }
            drawings[slice.pageIndex] = ink.input(session: snapshot.sessionID, pageIndex: slice.pageIndex,
                                                  revision: slice.inkRevision, drawing: slice.drawing)
        }
        let live = strokes.map { stroke in
            // The samples are shared with the model, not copied, and the encoder reads only the ones the Mac lacks.
            PresentLiveInput(id: stroke.id, pageIndex: stroke.pageIndex, rgba: StudentDisplayModel.rgba(stroke.style.color),
                             width: stroke.style.width, points: stroke.points, predicted: stroke.predicted)
        }
        return PresentInput(view: view, session: snapshot.sessionID, pages: pages, ink: drawings, live: live)
    }
}

/// Holds the controller weakly for the display link, which retains its target until invalidated.
@MainActor
private final class PresentTicker: NSObject {
    weak var controller: PresentController?
    init(_ controller: PresentController) { self.controller = controller }
    @objc func tick(_ link: CADisplayLink) {
        guard let controller else { return link.invalidate() }
        controller.tick()
    }
}

/// Each shown page's paper as a one-page PDF (or a JPEG when that PDF is too large), made once per page off the main
/// thread from a copy of the page, and kept for the pages most recently shown.
@MainActor
final class PresentPaperCache {
    struct Ready {
        let asset: PresentAsset
        let size: CGSize
    }

    /// A one-page PDF larger than this is sent as a JPEG instead.
    nonisolated static let maxPDFBytes = 6_000_000
    nonisolated static let jpegLongestSide: CGFloat = 2_400
    static let capacity = 24

    private struct Key: Hashable {
        let page: ObjectIdentifier
        let rotation: Int
        let box: [CGFloat]
        /// EP248: the page's homework marks are part of its paper here, so other marks are another paper.
        let marks: [CGFloat]

        func isSamePage(as other: Key) -> Bool { page == other.page && rotation == other.rotation && box == other.box }
    }

    private var ready: [Key: (page: PDFPage, paper: Ready)] = [:]
    private var order: [Key] = []
    private var pending: Set<Key> = []
    private var epoch = 0

    /// The page's paper with `homeworkMarks` drawn on it; nil while it is being made. When only the marks changed, the
    /// Mac keeps the paper it shows for that moment, rather than show the page without any.
    func paper(for page: PDFPage, homeworkMarks: [CGRect] = []) -> Ready? {
        let box = page.bounds(for: .cropBox)
        let key = Key(page: ObjectIdentifier(page), rotation: page.rotation, box: [box.minX, box.minY, box.width, box.height],
                      marks: homeworkMarks.flatMap { [$0.minX, $0.minY, $0.width, $0.height] })
        if let entry = ready[key], entry.page === page {
            order.removeAll { $0 == key }
            order.append(key)
            return entry.paper
        }
        let shown = order.last { $0.isSamePage(as: key) }.flatMap { ready[$0] }.flatMap { $0.page === page ? $0.paper : nil }
        guard !pending.contains(key) else { return shown }
        guard let copy = page.copy() as? PDFPage else { return nil }
        pending.insert(key)
        let size = page.displayedSize
        let job = SendablePage(page: copy)
        let epoch = self.epoch
        Task.detached(priority: .userInitiated) { [weak self] in
            let asset = Self.makeAsset(job.page, size: size, homeworkMarks: homeworkMarks)
            await self?.finish(key, page: page, asset: asset, size: size, epoch: epoch)
        }
        return shown
    }

    func removeAll() {
        ready = [:]
        order = []
        pending = []
        epoch += 1
    }

    /// Under memory pressure (EP160): two straddled pages of the Student copy and two of a Teacher copy shown to the
    /// class are the most one frame shows.
    static let keptUnderPressure = 4

    /// Keeps only the `count` papers shown most recently, so what is on the Mac now never waits for its paper again.
    func trim(keeping count: Int) {
        while order.count > max(count, 0) { ready[order.removeFirst()] = nil }
    }

    var count: Int { ready.count }

    private func finish(_ key: Key, page: PDFPage, asset: PresentAsset?, size: CGSize, epoch: Int) {
        guard epoch == self.epoch else { return }
        pending.remove(key)
        guard let asset else {
            // Paper that cannot be made leaves none behind with other marks.
            for old in order.filter({ $0.isSamePage(as: key) }) { ready[old] = nil }
            order.removeAll { $0.isSamePage(as: key) }
            return
        }
        ready[key] = (page, Ready(asset: asset, size: size))
        order.removeAll { $0 == key }
        order.append(key)
        while order.count > Self.capacity { ready[order.removeFirst()] = nil }
    }

    /// The page as a PDF of its own. EP248: with homework marks it is drawn afresh, as vectors, with them on it; with
    /// none it is made exactly as before there were any.
    nonisolated private static func pdfData(_ page: PDFPage, size: CGSize, homeworkMarks: [CGRect]) -> Data? {
        guard !homeworkMarks.isEmpty, size.width > 0, size.height > 0 else {
            let document = PDFDocument()
            document.insert(page, at: 0)
            return document.dataRepresentation()
        }
        return UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: size)).pdfData { context in
            context.beginPage()
            let cg = context.cgContext
            cg.saveGState()
            cg.translateBy(x: 0, y: size.height)
            cg.scaleBy(x: 1, y: -1)
            page.draw(with: .cropBox, to: cg)
            cg.restoreGState()
            HomeworkMarkStyle.draw(homeworkMarks, in: cg)
        }
    }

    nonisolated static func makeAsset(_ page: PDFPage, size: CGSize, homeworkMarks: [CGRect] = []) -> PresentAsset? {
        if let data = pdfData(page, size: size, homeworkMarks: homeworkMarks), data.count <= maxPDFBytes {
            return PresentAsset(kind: .pdf, bytes: data)
        }
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(4, jpegLongestSide / max(size.width, size.height))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let pixels = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let image = UIGraphicsImageRenderer(size: pixels, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: pixels))
            let cg = context.cgContext
            cg.saveGState()
            cg.translateBy(x: 0, y: pixels.height)
            cg.scaleBy(x: scale, y: -scale)
            page.draw(with: .cropBox, to: cg)
            cg.restoreGState()
            cg.scaleBy(x: scale, y: scale)
            HomeworkMarkStyle.draw(homeworkMarks, in: cg)
        }
        return image.jpegData(compressionQuality: 0.85).map { PresentAsset(kind: .jpeg, bytes: $0) }
    }
}

/// A page copy handed to one background job and used by nothing else.
private struct SendablePage: @unchecked Sendable {
    let page: PDFPage
}

/// A committed drawing handed to the sender's queue. `PKDrawing` is a value; this copy is never changed.
private struct SendableDrawing: @unchecked Sendable {
    let drawing: PKDrawing
}

/// Stroke fingerprints for each shown page, worked out once per ink revision rather than every frame.
@MainActor
final class PresentInkCache {
    private var entries: [Int: (session: UUID, revision: UInt64, strokes: [PresentStrokeID])] = [:]

    func input(session: UUID, pageIndex: Int, revision: UInt64, drawing: PKDrawing) -> PresentInkInput {
        let strokes: [PresentStrokeID]
        if let entry = entries[pageIndex], entry.session == session, entry.revision == revision {
            strokes = entry.strokes
        } else {
            strokes = drawing.strokes.map {
                PresentStrokeID(created: $0.path.creationDate.timeIntervalSinceReferenceDate, points: $0.path.count,
                                bounds: $0.renderBounds)
            }
            entries[pageIndex] = (session, revision, strokes)
            if entries.count > 8 { entries = entries.filter { $0.key == pageIndex } }
        }
        let box = SendableDrawing(drawing: drawing)
        return PresentInkInput(revision: revision, strokes: strokes) { range in
            let all = box.drawing.strokes
            guard range.lowerBound >= 0, range.upperBound <= all.count else { return box.drawing.dataRepresentation() }
            if range == 0..<all.count { return box.drawing.dataRepresentation() }
            return PKDrawing(strokes: Array(all[range])).dataRepresentation()
        }
    }

    func removeAll() { entries = [:] }
}

/// The Present control's light: a small dot, green when the Mac shows the presentation, amber while connecting.
struct PresentStatusDot: View {
    @ObservedObject var present: PresentController
    var body: some View {
        if let color = present.light.dotColor {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
                .overlay(Circle().stroke(Color.white.opacity(0.8), lineWidth: 1))
                .accessibilityLabel(present.light.title)
        }
    }
}

/// Present on Mac, in the Sharing menus: a checkmarked toggle and one line of status under it; while presenting,
/// the lesson recording's Start or End lesson (EP129).
struct PresentOnMacRows: View {
    @ObservedObject var present: PresentController
    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { present.isOn }, set: { present.setOn($0) })) {
                Label("Present on Mac", systemImage: "macbook.and.ipad")
            }
            if present.light != .off {
                Text(present.light.title)
            }
        } footer: {
            Text("Shows the student view on your Mac over a direct wireless link. No Wi-Fi network needed.")
        }
        PresentLessonRows(present: present)
    }
}

/// Start lesson or End lesson, while presenting to a Mac. The Mac records its presentation and the BOYA microphone.
struct PresentLessonRows: View {
    @ObservedObject var present: PresentController
    var body: some View {
        if present.isOn, present.light == .connected || present.lesson != nil {
            Section {
                if !present.macRecords {
                    Text("Update Ember Companion on your Mac to record lessons")
                } else if present.isRecordingLesson {
                    Button(role: .destructive) { present.endLesson() } label: {
                        Label("End lesson", systemImage: "stop.circle")
                    }
                    .disabled(present.pendingLesson != nil)
                    Text(PresentLessonText.line(present.lesson))
                } else {
                    Button { present.startLesson() } label: {
                        Label("Start lesson", systemImage: "record.circle")
                    }
                    .disabled(present.pendingLesson != nil)
                    if let line = PresentLessonText.idleLine(present.lesson, pending: present.pendingLesson != nil) { Text(line) }
                }
            } footer: {
                if present.macRecords {
                    Text("Your Mac records the presentation and the BOYA microphone. A Teacher copy is recorded only when you flip to it.")
                }
            }
        }
    }
}

enum PresentLessonText {
    /// The recording's line in the menu: the time, the microphone and any warning.
    static func line(_ status: PresentLessonStatus?, now: Date = Date()) -> String {
        guard let status else { return "" }
        var parts = ["Recording \(elapsed(status, now: now))"]
        if let mic = status.micName { parts.append(status.micIsFallback ? "\(mic), not the BOYA" : mic) }
        if let warning = status.warning { parts.append(warning) }
        return parts.joined(separator: " · ")
    }

    /// EP230: only while the Mac records and says it has no camera; an older Companion never says, and nothing is guessed.
    static func saysNoCamera(_ status: PresentLessonStatus?) -> Bool {
        status?.state == .recording && status?.cameraMissing == true
    }

    static func idleLine(_ status: PresentLessonStatus?, pending: Bool) -> String? {
        if pending { return "Waiting for your Mac…" }
        switch status?.state {
        case .failed: return status?.message
        case .needsMicChoice: return status?.message
        default: return nil
        }
    }

    /// Minutes and seconds since the Mac started recording.
    static func elapsed(_ status: PresentLessonStatus, now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(status.startedAt ?? now)))
        return seconds >= 3_600
            ? String(format: "%d:%02d:%02d", seconds / 3_600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// Over every screen of the iPad's main scene while the Mac records (EP129): a red REC badge with the time, amber
/// with the warning while the microphone is silent or disconnected; the question when the BOYA is missing; and the
/// question when Present is turned off during a recording. Never on the student view or the Mac's picture. Beside the
/// REC badge, while the class view is frozen, the Frozen badge (EP152). Against the REC badge, while the Mac says the
/// lesson records with no camera, a quiet "No camera" (EP230).
struct PresentLessonChrome: ViewModifier {
    @ObservedObject var present: PresentController
    /// EP152: the class view's freeze, for the Frozen badge; nil draws none.
    var presentation: PresentationState?

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottomLeading) {
                // The badges stand on the bottom edge, so "No camera" coming or going above them moves neither, and it
                // takes no width from a microphone warning.
                VStack(alignment: .leading, spacing: 5) {
                    if PresentLessonText.saysNoCamera(present.lesson) { PresentNoCameraLabel() }
                    HStack(spacing: 8) {
                        if present.isRecordingLesson, let lesson = present.lesson {
                            PresentLessonBadge(present: present, lesson: lesson)
                        }
                        if let presentation {
                            ClassViewFrozenBadge(freeze: presentation.student.freeze) { presentation.setFrozen(false) }
                        }
                    }
                }
                .padding(.leading, 16)
                .padding(.bottom, 16)
            }
            .alert("BOYA microphone not connected", isPresented: Binding(get: { present.asksForMicChoice }, set: { _ in })) {
                Button("Record with built-in mic anyway") { present.startLessonWithBuiltInMic() }
                Button("Cancel", role: .cancel) { present.endLesson() }
            } message: {
                Text("Plug the BOYA receiver into your Mac and start again, or record with the Mac's built-in microphone.")
            }
            .confirmationDialog("Your Mac is recording this lesson", isPresented: $present.confirmingStop, titleVisibility: .visible) {
                Button("End lesson and stop presenting", role: .destructive) { Task { await present.endLessonAndStop() } }
                Button("Stop presenting, keep recording") { present.stop() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("If you keep recording, end the lesson from Ember Companion on the Mac.")
            }
            .alert("Lesson recording", isPresented: Binding(get: { present.lessonProblem != nil }, set: { if !$0 { present.lessonProblem = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(present.lessonProblem ?? "")
            }
    }
}

/// The REC badge: tap for End lesson.
struct PresentLessonBadge: View {
    @ObservedObject var present: PresentController
    let lesson: PresentLessonStatus

    var body: some View {
        Menu {
            Button(role: .destructive) { present.endLesson() } label: { Label("End lesson", systemImage: "stop.circle") }
        } label: {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                PresentLessonBadgeLabel(lesson: lesson, now: context.date)
            }
        }
        .accessibilityLabel(lesson.warning.map { "Recording lesson. \($0)" } ?? "Recording lesson")
    }
}

/// The badge itself: red with the time, amber with the warning.
struct PresentLessonBadgeLabel: View {
    let lesson: PresentLessonStatus
    let now: Date

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: lesson.warning == nil ? "record.circle.fill" : "exclamationmark.triangle.fill")
            Text(lesson.warning ?? "REC \(PresentLessonText.elapsed(lesson, now: now))")
                .monospacedDigit()
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Capsule().fill(lesson.warning == nil ? Color.red : Color.orange))
        .shadow(color: .black.opacity(0.2), radius: 3, y: 1)
    }
}

/// EP230: "No camera", small, dark on a plain surface so it can be read at a glance, without the colour of the red or
/// amber badge, which stays the one that stands out. It is only words: touches and the Pencil go through it to the page.
struct PresentNoCameraLabel: View {
    var body: some View {
        Label("No camera", systemImage: "video.slash")
            .labelStyle(.titleAndIcon)
            .font(.caption2.weight(.medium))
            .foregroundStyle(Theme.text)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Theme.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.line))
            .allowsHitTesting(false)
            .accessibilityIdentifier("PresentNoCamera")
    }
}
