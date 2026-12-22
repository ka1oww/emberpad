#if DEBUG && os(iOS)
import Metal
import PencilKit
import QuartzCore
import UIKit

/// EP223 stage 0: the engine's own writing surface, for the Device checks screen and the device stress test only. A
/// page of ink drawn by `InkEngineRenderer` into a transparent Metal layer over white paper, with the Pencil writing
/// on it through the same `LiveInkRecognizer` and `PenFeel` shaping the real page uses, fingers to pinch and pan, and
/// the numbers the spike is judged on: pen to ink, the visible screen's redraw, frames a second while pinching and
/// memory. PencilKit stays the app's only real writing surface; nothing here touches a document.
final class InkEngineCanvas: UIView {
    enum Tool: String, CaseIterable, Identifiable {
        case pen, highlighter, eraser
        var id: String { rawValue }
    }

    override static var layerClass: AnyClass { CAMetalLayer.self }
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    let renderer: InkEngineRenderer
    private(set) var page: InkEnginePage
    private var pageBuffers: InkEngineRenderer.Buffers?
    /// The strokes the screen shows, kept while neither the page nor the view changes: most frames of writing.
    private var shown: (generation: Int, count: Int, rect: CGRect, strokes: [Int])?

    var tool: Tool = .pen
    /// EmberPad's pen widths are 1.5, 2.5 and 4; its highlighter's 7.5, 8 and 19.6.
    var penWidth: CGFloat = 2.5
    var highlighterWidth: CGFloat = 8
    var penColor: UIColor = InkEngineSynthetic.penColor
    /// The partial eraser's radius in page points.
    var eraserRadius: CGFloat = 8

    /// Page points to screen points: a page point `p` is at `offset + p * zoom` in the view.
    private(set) var zoom: CGFloat = 1
    private(set) var offset: CGPoint = .zero
    private var fitted = false

    // Live ink
    let inkRecognizer = LiveInkRecognizer()
    private var written: [PKStrokePoint] = []
    private var predicted: [PKStrokePoint] = []
    private var writtenStart: TimeInterval = 0
    /// Where in `written` each sample whose force and angle the Pencil will still correct is, by its key.
    private var estimates: [Int: Int] = [:]
    private var ring: InkEngineStroke?
    private var lastErase: CGPoint?
    private var undo: [Change] = []
    private enum Change { case stroke, erase([Int]) }

    // Frames
    private var displayLink: CADisplayLink?
    private var updateLink: AnyObject?
    private var dirty = true
    private var frameID = 0
    /// Whether to ask the system for low-latency frames (`UIUpdateLink`, iOS 18): on by default.
    var lowLatency = true { didSet { if lowLatency != oldValue { startFrames() } } }

    // Numbers
    private(set) var ledger = InkEngineLatencyLedger()
    /// The GPU's time to draw the visible screen, and the CPU's time to find and encode it, in milliseconds.
    private(set) var redrawGPU = InkEngineSeries()
    private(set) var redrawCPU = InkEngineSeries()
    /// The two together, frame by frame: what the redraw pass mark is held against.
    private(set) var redrawTotal = InkEngineSeries()
    /// How long each frame waited for the display to hand back a buffer to draw in.
    private(set) var drawableWait = InkEngineSeries()
    /// Display frames for which the system gave the page the Pencil's samples late in the frame, as `lowLatency` asks.
    private(set) var lowLatencyFrames = 0
    private(set) var pinchClock = InkEngineFrameClock()
    private(set) var pinchRedraw = InkEngineSeries()
    private var pinching = false
    private var pinchTest: (start: CFTimeInterval, duration: CFTimeInterval, from: CGFloat, to: CGFloat, center: CGPoint,
                            done: (() -> Void)?)?
    /// Called on the main thread after each frame's numbers change, at most a few times a second.
    var onNumbers: (() -> Void)?
    private var lastNumbers: CFTimeInterval = 0
    private(set) var piecesDrawn = 0

    init(page: InkEnginePage, renderer: InkEngineRenderer) {
        self.page = page
        self.renderer = renderer
        super.init(frame: .zero)
        backgroundColor = .white
        isOpaque = true
        metalLayer.device = renderer.device
        metalLayer.pixelFormat = renderer.pixelFormat
        metalLayer.framebufferOnly = true
        // One more than the two a frame needs, so a frame the display is slow to take back never holds up the main thread.
        metalLayer.maximumDrawableCount = 3
        metalLayer.presentsWithTransaction = false
        metalLayer.isOpaque = false
        // Over the white paper the ink multiplies, as `PageInkView` lays PencilKit's ink over the PDF.
        metalLayer.compositingFilter = "multiplyBlendMode"
        isMultipleTouchEnabled = true
        setUpInput()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // MARK: The page

    /// Puts `strokes` on the page in place of what it holds.
    func load(_ strokes: [PKStroke]) {
        page = InkEnginePage(size: page.size, strokes: strokes.map { InkEngineStroke($0) })
        pageBuffers = nil
        shown = nil
        undo = []
        writtenStrokes = []
        setNeedsRedraw()
    }

    func clear() {
        page.removeAll()
        undo = []
        writtenStrokes = []
        setNeedsRedraw()
    }

    func undoLast() {
        guard let change = undo.popLast() else { return }
        switch change {
        case .stroke:
            page.removeLast()
            writtenStrokes.removeLast()
        case .erase(let counts): page.restoreCuts(counts)
        }
        setNeedsRedraw()
    }

    var strokeCount: Int { page.strokes.count }

    /// The strokes written here, as EmberPad would hand them to PencilKit, for the side-by-side look. The eraser's
    /// cuts are not in them.
    private(set) var writtenStrokes: [PKStroke] = []

    func resetNumbers() {
        ledger.reset()
        redrawGPU = InkEngineSeries()
        redrawCPU = InkEngineSeries()
        redrawTotal = InkEngineSeries()
        drawableWait = InkEngineSeries()
        lowLatencyFrames = 0
        pinchClock.reset()
        pinchRedraw = InkEngineSeries()
        onNumbers?()
    }

    // MARK: Zoom

    /// The zoom at which the page's width fills the view.
    var fitZoom: CGFloat { bounds.width > 0 ? bounds.width / page.size.width : 1 }

    func fit() {
        guard bounds.width > 0 else { return }
        zoom = fitZoom
        offset = CGPoint(x: 0, y: max(0, (bounds.height - page.size.height * zoom) / 2))
        fitted = true
        setNeedsRedraw()
    }

    /// Zooms by `factor` about the view point `center`, keeping the page point there in place.
    func zoom(by factor: CGFloat, about center: CGPoint) {
        let newZoom = min(max(zoom * factor, fitZoom * 0.5), fitZoom * 12)
        let pagePoint = toPage(center)
        zoom = newZoom
        offset = CGPoint(x: center.x - pagePoint.x * zoom, y: center.y - pagePoint.y * zoom)
        setNeedsRedraw()
    }

    func pan(by delta: CGPoint) {
        offset.x += delta.x
        offset.y += delta.y
        setNeedsRedraw()
    }

    func toPage(_ point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - offset.x) / zoom, y: (point.y - offset.y) / zoom)
    }

    /// Zooms from the fitted page to `factor` times it and back, about the view's centre, over `duration` seconds,
    /// redrawing every frame, and counts the frames shown. The numbers are in `pinchClock` and `pinchRedraw`.
    func runPinchTest(factor: CGFloat = 8, duration: CFTimeInterval = 4, done: (() -> Void)? = nil) {
        fit()
        pinchClock.reset()
        pinchRedraw = InkEngineSeries()
        pinching = true
        pinchTest = (CACurrentMediaTime(), duration, fitZoom, fitZoom * factor,
                     CGPoint(x: bounds.midX, y: bounds.midY), done)
        setNeedsRedraw()
    }

    var isRunningPinchTest: Bool { pinchTest != nil }

    private func stepPinchTest(at now: CFTimeInterval) {
        guard let test = pinchTest else { return }
        let t = min(1, (now - test.start) / test.duration)
        // Out and back, eased, as a two-finger pinch moves.
        let phase = t < 0.5 ? t * 2 : (1 - t) * 2
        let eased = 0.5 - 0.5 * cos(.pi * phase)
        let target = test.from * pow(test.to / test.from, eased)
        zoom(by: target / zoom, about: test.center)
        if t >= 1 {
            pinchTest = nil
            pinching = false
            fit()
            test.done?()
            onNumbers?()
        }
    }

    // MARK: Input

    private func setUpInput() {
        inkRecognizer.strokeTarget = { [weak self] _ in self }
        inkRecognizer.onStroke = { [weak self] event in self?.handle(event) }
        inkRecognizer.onEstimatedUpdate = { [weak self] samples in self?.correct(samples) }
        addGestureRecognizer(inkRecognizer)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        pinch.allowedTouchTypes = [UITouch.TouchType.direct.rawValue as NSNumber]
        addGestureRecognizer(pinch)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.allowedTouchTypes = [UITouch.TouchType.direct.rawValue as NSNumber]
        pan.maximumNumberOfTouches = 2
        addGestureRecognizer(pan)
        pinch.delegate = self
        pan.delegate = self
    }

    @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            pinching = true
            pinchClock.reset()
            pinchRedraw = InkEngineSeries()
        case .changed:
            zoom(by: gesture.scale, about: gesture.location(in: self))
            gesture.scale = 1
        default:
            pinching = false
            onNumbers?()
        }
    }

    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        pan(by: gesture.translation(in: self))
        gesture.setTranslation(.zero, in: self)
    }

    private func handle(_ event: LiveInkRecognizer.Event) {
        switch event {
        case .began(let samples):
            written = []
            estimates = [:]
            writtenStart = samples.first?.time ?? CACurrentMediaTime()
            lastErase = nil
            if tool == .eraser { undo.append(.erase(page.beginErase())) }
            add(samples, predicted: [], lifted: false)
        case .moved(let samples, let predicted):
            add(samples, predicted: predicted, lifted: false)
        case .ended(let samples):
            add(samples, predicted: [], lifted: true)
            commit()
        case .cancelled:
            if tool == .eraser, case .erase(let counts)? = undo.last {
                undo.removeLast()
                page.restoreCuts(counts)
            }
            ring = nil
            written = []
            predicted = []
            setNeedsRedraw()
        }
    }

    private func add(_ samples: [LiveInkSample], predicted: [LiveInkSample], lifted: Bool) {
        // Every sample's own time is the pen's time for pen to ink.
        for sample in samples { ledger.sample(at: sample.time) }
        switch tool {
        case .eraser:
            for sample in samples {
                let p = toPage(sample.location)
                page.erase(from: lastErase ?? p, to: p, radius: eraserRadius)
                lastErase = p
            }
            ring = lifted ? nil : samples.last.map { InkEngineStroke(ring: toPage($0.location), radius: eraserRadius) }
        case .pen, .highlighter:
            for sample in samples {
                if let key = sample.estimationUpdateIndex { estimates[key] = written.count }
                written.append(point(sample))
            }
            self.predicted = predicted.map(point)
        }
        setNeedsRedraw()
    }

    /// The Pencil's final force and angle for samples it first only estimated, while the stroke is still being written.
    private func correct(_ samples: [LiveInkSample]) {
        for sample in samples {
            guard let key = sample.estimationUpdateIndex, let k = estimates.removeValue(forKey: key), k < written.count else { continue }
            let old = written[k]
            written[k] = PKStrokePoint(location: old.location, timeOffset: old.timeOffset, size: old.size, opacity: old.opacity,
                                       force: sample.force, azimuth: sample.azimuth, altitude: sample.altitude)
        }
        if !samples.isEmpty { setNeedsRedraw() }
    }

    /// The stroke being written, as it would be committed now, with the Pencil's predicted samples on its end. Made
    /// once a frame, however many samples the frame brings.
    private func liveStroke() -> InkEngineStroke? {
        let path = written + predicted
        return path.isEmpty || tool == .eraser ? nil : InkEngineStroke(pkStroke(path, lifted: false))
    }

    private func commit() {
        defer { written = []; predicted = []; ring = nil; setNeedsRedraw() }
        guard tool != .eraser, !written.isEmpty else { return }
        let stroke = pkStroke(written, lifted: true)
        page.append(InkEngineStroke(stroke))
        writtenStrokes.append(stroke)
        undo.append(.stroke)
    }

    private func point(_ sample: LiveInkSample) -> PKStrokePoint {
        PKStrokePoint(location: toPage(sample.location), timeOffset: max(0, sample.time - writtenStart),
                      size: CGSize(width: 3, height: 3), opacity: 1, force: sample.force, azimuth: sample.azimuth,
                      altitude: sample.altitude)
    }

    /// The stroke EmberPad would commit for the Pencil's `path` with the current tool.
    private func pkStroke(_ path: [PKStrokePoint], lifted: Bool) -> PKStroke {
        let date = Date()
        if tool == .highlighter {
            return InkEngineSynthetic.highlightStroke(path.map(\.location), width: highlighterWidth, date: date)
        }
        return PenFeel.stroke(path, color: penColor, settings: PenFeelSettings(), toolWidth: penWidth, lifted: lifted,
                              creationDate: date)
    }

    // MARK: Frames

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { startFrames() } else { stopFrames() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = window?.screen.scale ?? traitCollection.displayScale
        contentScaleFactor = scale
        metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        if !fitted { fit() }
        setNeedsRedraw()
    }

    /// Asks for a frame. The low-latency link runs only while something waits to be drawn, so an idle page costs nothing.
    func setNeedsRedraw() {
        dirty = true
        keepFrames(true)
    }

    private func keepFrames(_ on: Bool) {
        if #available(iOS 18.0, *), let link = updateLink as? UIUpdateLink, link.requiresContinuousUpdates != on {
            link.requiresContinuousUpdates = on
        }
    }

    private func startFrames() {
        stopFrames()
        if #available(iOS 18.0, *), lowLatency {
            let link = UIUpdateLink(view: self)
            link.wantsLowLatencyEventDispatch = true
            link.wantsImmediatePresentation = true
            // Where a CADisplayLink's own callback comes, which is when the stress test reads PencilKit's ink.
            link.addAction(to: .beforeCADisplayLinkDispatch) { [weak self] _, _ in
                self?.ledger.displayFrame(at: CACurrentMediaTime())
            }
            link.addAction(to: .beforeLowLatencyCATransactionCommit) { [weak self] _, _ in
                self?.frame()
            }
            link.addAction(to: .beforeCATransactionCommit) { [weak self] _, info in
                // The Pencil's newest samples come later in this update: it is drawn once, after them.
                guard let self else { return }
                if info.isLowLatencyEventDispatchConfirmed { self.lowLatencyFrames += 1 } else { self.frame() }
            }
            // Only once it has actions: UIKit stops the app if a link without any asks for this.
            link.requiresContinuousUpdates = true
            link.isEnabled = true
            updateLink = link
        } else {
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
    }

    private func stopFrames() {
        displayLink?.invalidate()
        displayLink = nil
        if #available(iOS 18.0, *), let link = updateLink as? UIUpdateLink { link.isEnabled = false }
        updateLink = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        ledger.displayFrame(at: CACurrentMediaTime())
        frame()
    }

    /// Draws a frame when something changed since the last one.
    private func frame() {
        if pinchTest != nil { stepPinchTest(at: CACurrentMediaTime()) }
        guard dirty, bounds.width > 0 else {
            if pinchTest == nil, !ledger.awaitsDisplay { keepFrames(false) }
            return
        }
        dirty = false
        draw()
    }

    /// Draws the visible screen now: the page's ink, the stroke being written and the eraser's ring.
    func draw() {
        let asked = CACurrentMediaTime()
        guard let drawable = metalLayer.nextDrawable(), let commandBuffer = renderer.queue.makeCommandBuffer() else {
            dirty = true
            return
        }
        let started = CACurrentMediaTime()
        drawableWait.add((started - asked) * 1000)
        let onPage = renderer.buffers(for: page, updating: pageBuffers)
        pageBuffers = onPage
        let scale = contentScaleFactor
        let view = InkEngineRenderer.View(origin: CGPoint(x: -offset.x / zoom, y: -offset.y / zoom), scale: zoom * scale,
                                          pixels: metalLayer.drawableSize)
        var layers = [InkEngineRenderer.Layer(buffers: onPage, strokes: strokesShown(in: view.rect))]
        let extra = [liveStroke(), ring].compactMap { $0 }
        if !extra.isEmpty { layers.append(.init(buffers: renderer.buffers(for: extra), strokes: nil)) }
        // The page's paper is the white view behind; outside the page, a grey margin.
        piecesDrawn = renderer.encode(layers, view: view, page: page.size, into: drawable.texture,
                                      commandBuffer: commandBuffer) ?? 0
        frameID += 1
        let id = frameID
        let samples = ledger.pending
        ledger.frameEncoded(id)
        let cpuMs = (CACurrentMediaTime() - started) * 1000
        let wasPinching = pinching
        commandBuffer.addCompletedHandler { [weak self] buffer in
            let gpuMs = (buffer.gpuEndTime - buffer.gpuStartTime) * 1000
            let done = buffer.gpuEndTime > 0 ? buffer.gpuEndTime : CACurrentMediaTime()
            DispatchQueue.main.async {
                guard let self else { return }
                self.redrawGPU.add(gpuMs)
                self.redrawCPU.add(cpuMs)
                self.redrawTotal.add(cpuMs + gpuMs)
                if wasPinching { self.pinchRedraw.add(cpuMs + gpuMs) }
                self.ledger.frameCompleted(id, gpuDoneAt: done)
                #if targetEnvironment(simulator)
                // The Simulator gives no presentation time: its frames are timed to the GPU only.
                if !samples.isEmpty { self.ledger.framePresented(samples, at: 0) }
                if wasPinching { self.pinchClock.frame(at: done) }
                #endif
                self.numbersChanged()
            }
        }
        #if !targetEnvironment(simulator)
        drawable.addPresentedHandler { [weak self] shown in
            let at = shown.presentedTime
            DispatchQueue.main.async {
                guard let self else { return }
                if !samples.isEmpty { self.ledger.framePresented(samples, at: at) }
                if wasPinching { self.pinchClock.frame(at: at > 0 ? at : CACurrentMediaTime()) }
            }
        }
        #endif
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    /// `page.strokes(in: rect)`, looked for again only when a stroke came or went or the view moved.
    func strokesShown(in rect: CGRect) -> [Int] {
        if let shown, shown.generation == page.generation, shown.count == page.strokes.count, shown.rect == rect { return shown.strokes }
        let strokes = page.strokes(in: rect)
        shown = (page.generation, page.strokes.count, rect, strokes)
        return strokes
    }

    private func numbersChanged() {
        let now = CACurrentMediaTime()
        guard now - lastNumbers > 0.25 else { return }
        lastNumbers = now
        onNumbers?()
    }

    /// The page's own GPU memory: its pieces, stroke table and cuts.
    var gpuBytes: Int { pageBuffers?.bytes ?? 0 }
}

extension InkEngineCanvas: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        !(other is LiveInkRecognizer)
    }
}
#endif
