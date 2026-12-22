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
    private var writtenStart: TimeInterval = 0
    private var liveStroke: InkEngineStroke?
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
        metalLayer.maximumDrawableCount = 2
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
        undo = []
        setNeedsRedraw()
    }

    func clear() {
        page.removeAll()
        undo = []
        setNeedsRedraw()
    }

    func undoLast() {
        guard let change = undo.popLast() else { return }
        switch change {
        case .stroke: page.removeLast()
        case .erase(let counts): page.restoreCuts(counts)
        }
        setNeedsRedraw()
    }

    var strokeCount: Int { page.strokes.count }

    /// The page's strokes as PencilKit would hold them, for the side-by-side look (only the pen and highlighter
    /// strokes drawn here, uncut, are known as `PKStroke`s).
    private(set) var writtenStrokes: [PKStroke] = []

    func resetNumbers() {
        ledger.reset()
        redrawGPU = InkEngineSeries()
        redrawCPU = InkEngineSeries()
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
            writtenStart = samples.first?.time ?? CACurrentMediaTime()
            lastErase = nil
            if tool == .eraser { undo.append(.erase(page.cutCounts)) }
            add(samples, predicted: [], lifted: false)
        case .moved(let samples, let predicted):
            add(samples, predicted: predicted, lifted: false)
        case .ended(let samples):
            add(samples, predicted: [], lifted: true)
            commit()
        case .cancelled:
            liveStroke = nil
            ring = nil
            written = []
            setNeedsRedraw()
        }
    }

    private func add(_ samples: [LiveInkSample], predicted: [LiveInkSample], lifted: Bool) {
        // The newest sample is what this frame must show: its time is the pen's time for pen to ink.
        if let newest = samples.last { ledger.sample(at: newest.time) }
        for sample in samples { written.append(point(sample)) }
        switch tool {
        case .eraser:
            for sample in samples {
                let p = toPage(sample.location)
                page.erase(from: lastErase ?? p, to: p, radius: eraserRadius)
                lastErase = p
            }
            ring = lifted ? nil : samples.last.map { ringStroke(at: toPage($0.location)) }
        case .pen, .highlighter:
            let path = written + predicted.map(point)
            liveStroke = path.isEmpty ? nil : InkEngineStroke(pkStroke(path, lifted: lifted))
        }
        setNeedsRedraw()
    }

    private func commit() {
        defer { written = []; liveStroke = nil; ring = nil; setNeedsRedraw() }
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
            let size = InkEngineSynthetic.markerSize(forWidth: highlighterWidth)
            let points = path.map {
                PKStrokePoint(location: $0.location, timeOffset: $0.timeOffset, size: CGSize(width: size, height: size),
                              opacity: 1, force: $0.force, azimuth: $0.azimuth, altitude: $0.altitude)
            }
            return PKStroke(ink: PKInk(.marker, color: InkEngineSynthetic.highlighterColor),
                            path: PKStrokePath(controlPoints: points, creationDate: date))
        }
        return PenFeel.stroke(path, color: penColor, settings: PenFeelSettings(), toolWidth: penWidth, lifted: lifted,
                              creationDate: date)
    }

    /// The eraser's outline, drawn by the engine as a thin grey ring.
    private func ringStroke(at p: CGPoint) -> InkEngineStroke {
        InkEngineStroke(ring: p, radius: eraserRadius)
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
            link.requiresContinuousUpdates = true
            link.addAction(to: .beforeLowLatencyCATransactionCommit) { [weak self] _, info in
                self?.frame(at: info.modelTime)
            }
            link.addAction(to: .beforeCATransactionCommit) { [weak self] _, info in
                self?.frame(at: info.modelTime)
            }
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

    @objc private func tick(_ link: CADisplayLink) { frame(at: link.timestamp) }

    /// Draws a frame when something changed since the last one.
    private func frame(at now: CFTimeInterval) {
        if pinchTest != nil { stepPinchTest(at: CACurrentMediaTime()) }
        guard dirty, bounds.width > 0 else {
            if pinchTest == nil { keepFrames(false) }
            return
        }
        dirty = false
        draw()
    }

    /// Draws the visible screen now: the page's ink, the stroke being written and the eraser's ring.
    func draw() {
        guard let drawable = metalLayer.nextDrawable(), let commandBuffer = renderer.queue.makeCommandBuffer() else { return }
        let started = CACurrentMediaTime()
        if pageBuffers?.revision != page.revision {
            pageBuffers = renderer.buffers(for: page.strokes, revision: page.revision)
        }
        let scale = contentScaleFactor
        let view = InkEngineRenderer.View(origin: CGPoint(x: -offset.x / zoom, y: -offset.y / zoom), scale: zoom * scale,
                                          pixels: metalLayer.drawableSize)
        var layers = [InkEngineRenderer.Layer(buffers: pageBuffers!, strokes: page.strokes(in: view.rect))]
        let extra = [liveStroke, ring].compactMap { $0 }
        if !extra.isEmpty { layers.append(.init(buffers: renderer.buffers(for: extra, revision: 0), strokes: nil)) }
        // The page's paper is the white view behind; outside the page, a grey margin.
        piecesDrawn = renderer.encode(layers, view: view, page: page.size, into: drawable.texture,
                                      commandBuffer: commandBuffer)
        frameID += 1
        let id = frameID
        let encoded = ledger.frameEncoded(id)
        let cpuMs = (CACurrentMediaTime() - started) * 1000
        let wasPinching = pinching
        commandBuffer.addCompletedHandler { [weak self] buffer in
            let gpuMs = (buffer.gpuEndTime - buffer.gpuStartTime) * 1000
            let done = buffer.gpuEndTime > 0 ? buffer.gpuEndTime : CACurrentMediaTime()
            DispatchQueue.main.async {
                guard let self else { return }
                self.redrawGPU.add(gpuMs)
                self.redrawCPU.add(cpuMs)
                if wasPinching { self.pinchRedraw.add(gpuMs) }
                if encoded > 0 { self.ledger.frameCompleted(id, gpuDoneAt: done) }
                #if targetEnvironment(simulator)
                // The Simulator gives no presentation time: its frames are timed to the GPU only.
                if encoded > 0 { self.ledger.framePresented(id, at: 0) }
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
                if encoded > 0 { self.ledger.framePresented(id, at: at) }
                if wasPinching { self.pinchClock.frame(at: at > 0 ? at : CACurrentMediaTime()) }
            }
        }
        #endif
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private func numbersChanged() {
        let now = CACurrentMediaTime()
        guard now - lastNumbers > 0.25 else { return }
        lastNumbers = now
        onNumbers?()
    }

    /// The renderer's GPU memory: the page's buffers and its scratch buffers.
    var gpuBytes: Int { (pageBuffers?.bytes ?? 0) + renderer.scratchBytes }
}

extension InkEngineCanvas: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        !(other is LiveInkRecognizer)
    }
}
#endif
