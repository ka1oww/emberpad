#if DEBUG
import PDFKit
import PencilKit
import UIKit
import XCTest
@testable import EmberPad

// EP223 stage 0: the ink engine's part of the device stress test. The same synthetic writing the PencilKit scenarios do,
// an erase and a pinch, on the engine's own surface (`InkEngineCanvas`) holding an A3 page of 1600 strokes, recorded in the
// same summary beside PencilKit's rows and held to the spike's pass marks (`InkEnginePassMarks`). PencilKit is measured on
// the same page where it has no scenario of its own.
//
// On a Simulator the numbers are the Mac's, so a missed pass mark there is reported and not failed on.

extension DeviceDrawingStressTests {
    private static let strokes = 1600

    /// The pen, on the brackets of `test02_FountainPenFastBrackets`: compare with `fountainPen.brackets`.
    func test30_InkEngineBrackets() throws {
        let stage = try InkEngineStage(strokes: InkEngineSynthetic.page(strokes: Self.strokes))
        for (row, gap) in [0.005, 0.01, 0.02].enumerated() {
            for n in 0..<24 {
                let origin = CGPoint(x: 40 + CGFloat(n % 12) * 44, y: 170 + CGFloat(row * 2 + n / 12) * 62)
                stage.pen(StressInk.samples(StressInk.bracket(at: origin), speed: 520, seed: UInt64(row * 100 + n)))
                StressPage.pump(gap)
            }
        }
        finishWriting(stage, tool: "engine.brackets", title: "Ink engine, fast brackets", written: 72)
    }

    /// The pen, on the lines of `test03_LongWriting`: compare with `fountainPen.longWriting`.
    func test31_InkEngineLongWriting() throws {
        let stage = try InkEngineStage(strokes: InkEngineSynthetic.page(strokes: Self.strokes))
        var written = 0
        let lines: [(String, Bool, CGFloat)] = [("the quick brown fox jumps", false, 180), ("over the lazy dogs", true, 260),
                                                ("now write some more words", false, 340), ("and keep on writing", true, 420)]
        for (n, line) in lines.enumerated() {
            for (k, stroke) in ScribbleFixtures.handwriting(line.0, at: CGPoint(x: 50, y: line.2), joined: line.1).enumerated() {
                stage.pen(StressInk.samples(stroke, speed: line.1 ? 320 : 240, seed: UInt64(n * 1000 + k)))
                written += 1
                StressPage.pump([0.03, 0.06, 0.012, 0.09][k % 4])
            }
        }
        finishWriting(stage, tool: "engine.longWriting", title: "Ink engine, long writing", written: written)
    }

    private func finishWriting(_ stage: InkEngineStage, tool: String, title: String, written: Int) {
        StressPage.pump(0.3)
        let canvas = stage.canvas, ledger = canvas.ledger
        var result = InkEngineResult(tool: tool, title: title, began: stage.began)
        result.passMark("pen to ink", ledger.penToInk, atMost: InkEnginePassMarks.penToInkP95Ms)
        result.passMark("visible-screen redraw", canvas.redrawTotal, atMost: InkEnginePassMarks.redrawMs)
        result.report("pen to screen", ledger.penToScreen, target: InkEnginePassMarks.penToScreenP95Ms)
        result.report("pen to GPU done", ledger.penToGPU)
        result.report("redraw, GPU part", canvas.redrawGPU)
        result.report("redraw, CPU part", canvas.redrawCPU)
        result.report("wait for a display buffer", canvas.drawableWait)
        result.metrics["penToInkP50Ms"] = ledger.penToInk.p50
        result.metrics["penToInkP95Ms"] = ledger.penToInk.p95
        result.metrics["penToInkMaxMs"] = ledger.penToInk.max
        result.metrics["penToInkSamples"] = Double(ledger.penToInk.count)
        result.metrics["penToScreenP50Ms"] = ledger.penToScreen.p50
        result.metrics["penToScreenP95Ms"] = ledger.penToScreen.p95
        result.metrics["redrawP95Ms"] = canvas.redrawTotal.p95
        result.metrics["redrawGPUP95Ms"] = canvas.redrawGPU.p95
        result.metrics["lowLatencyFrames"] = Double(canvas.lowLatencyFrames)
        result.notes.append("the system gave low-latency frames for \(canvas.lowLatencyFrames) of \(canvas.redrawTotal.count) drawn")
        result.frames(stage)
        let count = canvas.strokeCount - stage.loaded
        result.check("every stroke is on the page", count == written, "\(count) of \(written) strokes")
        if ledger.framesWithoutPresentTime > 0 { result.notes.append("\(ledger.framesWithoutPresentTime) frames had no presentation time") }
        result.notes.append("the page held \(stage.loaded) strokes before the writing began")
        result.record()
        stage.close()
    }

    /// The engine's eraser swept through a full page: from each Pencil sample to the frame without the ink it took, and
    /// afterwards exactly the eraser's circle gone. PencilKit's erasers are `wholeStrokeEraser` and `partialEraser`.
    func test32_InkEngineErase() throws {
        let stage = try InkEngineStage(strokes: InkEngineSynthetic.page(strokes: Self.strokes))
        let canvas = stage.canvas
        canvas.tool = .eraser
        var swept: [CGPoint] = []
        for n in 0..<12 {
            let y = 80 + CGFloat(n) * 34
            let samples = StressInk.samples(StressInk.line(from: CGPoint(x: 80, y: y), to: CGPoint(x: 560, y: y + 14)), speed: 900, seed: UInt64(n))
            stage.pen(samples)
            swept += samples
            StressPage.pump(0.05)
        }
        StressPage.pump(0.3)
        var result = InkEngineResult(tool: "engine.eraser", title: "Ink engine, eraser", began: stage.began)
        result.report("eraser to screen change (next display frame)", canvas.ledger.penToInk)
        result.passMark("visible-screen redraw", canvas.redrawTotal, atMost: InkEnginePassMarks.redrawMs)
        result.report("redraw, GPU part", canvas.redrawGPU)
        result.report("redraw, CPU part", canvas.redrawCPU)
        result.metrics["eraseP95Ms"] = canvas.ledger.penToInk.p95
        result.metrics["eraseMaxMs"] = canvas.ledger.penToInk.max
        result.metrics["redrawP95Ms"] = canvas.redrawTotal.p95
        result.frames(stage)
        // The page's ink where the eraser passed, read back.
        let scale: CGFloat = 2, rect = CGRect(x: 60, y: 60, width: 520, height: 440)
        let pixels = canvas.renderer.image(canvas.page.strokes, view: .init(origin: rect.origin, scale: scale,
                                                                             pixels: CGSize(width: rect.width * scale, height: rect.height * scale)))?.pixels ?? []
        let left = swept.filter { p in
            let index = (Int((p.y - rect.minY) * scale) * Int(rect.width * scale) + Int((p.x - rect.minX) * scale)) * 4 + 3
            return pixels.indices.contains(index) && pixels[index] > 0
        }.count
        result.check("nothing is left where the eraser passed", !pixels.isEmpty && left == 0, "\(left) of \(swept.count) points still inked")
        result.check("the eraser cut ink", !canvas.page.cutStrokes.isEmpty, "\(canvas.page.cutStrokes.count) strokes cut")
        let cut = canvas.page.cutStrokes.count
        for _ in 0..<12 { canvas.undoLast() }
        result.check("undo puts back a sweep each", canvas.page.cutStrokes.isEmpty, "\(cut) cut strokes, \(canvas.page.cutStrokes.count) after 12 undos")
        result.record()
        stage.close()
    }

    /// A pinch from the fitted page to 8 times and back, redrawn sharp every frame, then the visible screen redrawn at each
    /// zoom, and PencilKit's canvas zoomed the same way over the same strokes.
    func test33_InkEnginePinchAndRedraw() throws {
        let strokes = InkEngineSynthetic.page(strokes: Self.strokes)
        let stage = try InkEngineStage(strokes: strokes)
        let canvas = stage.canvas
        canvas.runPinchTest(factor: 8, duration: 4)
        let deadline = CACurrentMediaTime() + 12
        while canvas.isRunningPinchTest, CACurrentMediaTime() < deadline { StressPage.pump(0.05) }
        StressPage.pump(0.2)
        var result = InkEngineResult(tool: "engine.pinch", title: "Ink engine, pinch to 8x and redraw", began: stage.began)
        result.passMark("pinch", canvas.pinchClock.fps, unit: "fps", atLeast: InkEnginePassMarks.pinchFPS)
        result.report("pinch frame gaps", canvas.pinchClock.gaps)
        result.report("redraw while pinching", canvas.pinchRedraw)
        result.metrics["pinchFPS"] = canvas.pinchClock.fps
        result.metrics["pinchFrameGapP95Ms"] = canvas.pinchClock.gaps.p95
        result.metrics["pinchFrameGapMaxMs"] = canvas.pinchClock.gaps.max
        result.metrics["pinchRedrawP95Ms"] = canvas.pinchRedraw.p95
        result.frames(stage)
        for factor in [1, 4, 8] as [CGFloat] {
            canvas.fit()
            canvas.zoom(by: factor, about: CGPoint(x: canvas.bounds.midX, y: canvas.bounds.midY))
            StressPage.pump(0.2)
            canvas.resetNumbers()
            for _ in 0..<60 { canvas.setNeedsRedraw(); StressPage.pump(1.0 / 60) }
            StressPage.pump(0.1)
            let name = factor == 1 ? "fit" : "\(Int(factor))x"
            result.passMark("visible-screen redraw at \(name)", canvas.redrawTotal, atMost: InkEnginePassMarks.redrawMs)
            result.report("GPU part at \(name)", canvas.redrawGPU)
            result.metrics["redraw_\(name)_P95Ms"] = canvas.redrawTotal.p95
            result.metrics["redraw_\(name)_GPUP95Ms"] = canvas.redrawGPU.p95
        }
        result.record()
        stage.close()

        let began = Date()
        let pencil = try PencilKitZoomStage(strokes: strokes)
        let clock = pencil.pinch(factor: 8, duration: 4)
        var beside = InkEngineResult(tool: "pencilKit.pinch", title: "PencilKit, the same pinch", began: began)
        beside.report("pinch", clock.fps, unit: "fps")
        beside.report("pinch frame gaps", clock.gaps)
        beside.metrics["pinchFPS"] = clock.fps
        beside.metrics["pinchFrameGapP95Ms"] = clock.gaps.p95
        beside.metrics["pinchFrameGapMaxMs"] = clock.gaps.max
        beside.notes.append("these are the main thread's display frames: PencilKit stretches the picture it has while zooming and draws it sharp afterwards")
        beside.record()
        pencil.close()
    }

    /// Memory above a page that shows only its PDF, at each zoom, for the engine and then for PencilKit's canvas.
    func test34_InkEngineMemory() throws {
        let began = Date()
        let host = try StressWindow()
        let pdf = PDFView(frame: host.view.bounds)
        pdf.document = PDFDocument(data: UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: InkEngineSynthetic.a3)).pdfData { context in
            context.beginPage()
            for line in 0..<40 {
                ("Synthetic question text, line \(line + 1), on an A3 page." as NSString)
                    .draw(at: CGPoint(x: 48, y: 40 + CGFloat(line) * 28), withAttributes: [.font: UIFont.systemFont(ofSize: 13)])
            }
        })
        pdf.displayMode = .singlePage
        host.view.addSubview(pdf)
        let fit = pdf.scaleFactorForSizeToFit
        pdf.minScaleFactor = fit; pdf.maxScaleFactor = fit * 8
        /// The highest footprint over the three zooms, each held for a moment.
        func highest(_ zoom: (CGFloat) -> Void) -> Double {
            [1, 4, 8, 1].map { factor -> Double in
                zoom(factor)
                StressPage.pump(0.8)
                return InkEngineMemory.megabytes(InkEngineMemory.footprintBytes() ?? 0)
            }.max() ?? 0
        }
        // What earlier scenarios used is still being given back: wait until the footprint has stopped falling.
        var lowest = Double.infinity
        let settled = CACurrentMediaTime() + 15
        while CACurrentMediaTime() < settled {
            StressPage.pump(1)
            let now = InkEngineMemory.megabytes(InkEngineMemory.footprintBytes() ?? 0)
            if now > lowest - 0.5 { break }
            lowest = now
        }
        let before = highest { pdf.scaleFactor = fit * $0 }
        let canvas = InkEngineCanvas(page: InkEnginePage(size: InkEngineSynthetic.a3), renderer: try InkEngineRenderer())
        canvas.frame = host.view.bounds
        host.view.addSubview(canvas)
        canvas.load(InkEngineSynthetic.page(strokes: Self.strokes))
        StressPage.pump(0.3)
        let engine = highest { factor in
            canvas.fit()
            canvas.zoom(by: factor, about: CGPoint(x: canvas.bounds.midX, y: canvas.bounds.midY))
        }
        let ownBuffers = Double(canvas.gpuBytes) / 1_048_576
        canvas.removeFromSuperview()
        StressPage.pump(0.5)
        let pencil = PencilKitZoomStage.canvas(InkEngineSynthetic.page(strokes: Self.strokes), frame: host.view.bounds)
        host.view.addSubview(pencil)
        let pencilFit = pencil.minimumZoomScale
        let pencilKit = highest { pencil.zoomScale = pencilFit * $0 }
        pencil.removeFromSuperview()
        StressPage.pump(1)
        // The PDF-only page again: were memory from earlier still going, the first reading would be too high and hide the
        // engine's own, so the lower of the two is the baseline.
        let after = highest { pdf.scaleFactor = fit * $0 }
        let baseline = min(before, after)
        var result = InkEngineResult(tool: "engine.memory", title: "Ink engine, memory above a PDF-only page", began: began)
        result.passMark("memory above a PDF-only page", engine - baseline, unit: "MB", atMost: InkEnginePassMarks.memoryAboveBaselineMB)
        result.report("PencilKit's canvas above the same page", pencilKit - baseline, unit: "MB")
        result.report("PDF-only page", baseline, unit: "MB")
        result.metrics["memoryAboveBaselineMB"] = engine - baseline
        result.metrics["pencilKitAboveBaselineMB"] = pencilKit - baseline
        result.metrics["baselineMB"] = baseline
        result.metrics["enginePageBuffersMB"] = ownBuffers
        result.notes.append(String(format: "the PDF-only page read %.1f MB before and %.1f MB after; the lower is the baseline", before, after))
        result.notes.append(String(format: "the engine's page (%d strokes) holds %.1f MB of its own buffers; the rest is the screen's", canvas.strokeCount, ownBuffers))
        result.notes.append("PencilKit is measured after the engine in the same run; some of its memory is held outside the app and is not counted")
        result.record()
        host.close()
    }

    /// The look on this GPU: the same strokes drawn by PencilKit and by the engine.
    func test35_InkEngineLook() throws {
        let renderer = try InkEngineRenderer()
        var result = InkEngineResult(tool: "engine.look", title: "Ink engine beside PencilKit, pixel by pixel", began: Date())
        let a3 = CGRect(origin: .zero, size: InkEngineSynthetic.a3)
        for (name, key, strokes, rect, scale) in [
            ("fountain pen at 2x", "pen2x", InkEngineSynthetic.penSampler(), InkEngineSynthetic.samplerRect, 2),
            ("fountain pen at 4x", "pen4x", InkEngineSynthetic.penSampler(), InkEngineSynthetic.samplerRect, 4),
            ("highlighter at 2x", "highlighter2x", InkEngineSynthetic.highlightSampler(), InkEngineSynthetic.highlightSamplerRect, 2),
            ("the A3 page at 2x", "a3Page2x", InkEngineSynthetic.page(strokes: Self.strokes), a3, 2)
        ] as [(String, String, [PKStroke], CGRect, CGFloat)] {
            let look = try XCTUnwrap(InkEngineLook.measure(strokes, rect: rect, scale: scale, renderer: renderer))
            result.look(name, look.result)
            result.metrics["look_\(key)_percent"] = look.result.share * 100
            for (side, pixels) in [("pencilkit", look.pencilKit), ("engine", look.engine)] where key == "pen4x" || key == "highlighter2x" {
                let image = InkEngineLook.image(pixels, width: Int(rect.width * scale), height: Int(rect.height * scale))
                guard let png = image.flatMap({ UIImage(cgImage: $0).pngData() }) else { continue }
                let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                attachment.name = "engine-look-\(key)-\(side).png"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
        result.record()
    }

    /// EP227: the page exported with the new ink and with PencilKit's, off the main thread as an export is, while the main
    /// thread keeps its frames: how long each takes, how large each PDF is, and that the new one has all its ink.
    func test36_InkEngineExport() throws {
        let page = CGRect(origin: .zero, size: InkEngineSynthetic.a3), drawing = PKDrawing(strokes: InkEngineSynthetic.page(strokes: Self.strokes))
        let ink = drawing.dataRepresentation()
        let paper = UIGraphicsPDFRenderer(bounds: page).pdfData { $0.beginPage() }
        let stage = try InkEngineStage(strokes: [])
        var result = InkEngineResult(tool: "engine.export", title: "Ink engine, PDF export", began: stage.began)
        XCTAssertNotNil(FlattenedExport.engineInk(drawing, page: page))
        var made: [Bool: Data] = [:]
        for newInk in [false, true, false, true] {
            let done = expectation(description: "exported")
            let began = CACurrentMediaTime()
            Task.detached(priority: .userInitiated) {
                let data = try? FlattenedExport.render(source: PDFDocument(data: paper)!, drawings: [0: ink], title: "Stress", newInk: newInk)
                await MainActor.run { made[newInk] = data; done.fulfill() }
            }
            wait(for: [done], timeout: 60)
            let name = newInk ? "newInk" : "pencilKit"
            // The first of each also warms up what the second finds ready; the second is reported.
            result.metrics["export_\(name)_ms"] = (CACurrentMediaTime() - began) * 1000
            result.metrics["export_\(name)_KB"] = Double(made[newInk]?.count ?? 0) / 1000
        }
        for (name, title) in [("newInk", "new ink"), ("pencilKit", "today's")] {
            result.report("export time, \(title)", result.metrics["export_\(name)_ms"], unit: "ms")
            result.report("PDF size, \(title)", result.metrics["export_\(name)_KB"], unit: "KB")
        }
        let pdf = try XCTUnwrap(made[true].flatMap { CGDataProvider(data: $0 as CFData) }.flatMap { CGPDFDocument($0)?.page(at: 1) })
        let width = Int(page.width * 2), height = Int(page.height * 2)
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        pixels.withUnsafeMutableBytes { raw in
            let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.scaleBy(x: 2, y: 2)
            context?.drawPDFPage(pdf)
        }
        result.look("the exported page at 2x", InkEngineLook.compare(pixels, InkEngineLook.pencilKitPixels(Array(drawing.strokes), rect: page, scale: 2)))
        result.notes.append("New ink (beta) was \(NewInkSetting.isOn() ? "on" : "off") for the whole run")
        result.record()
        stage.close()
    }

    /// EP228: the main thread's time for the class view to take each stroke that lands on a full page, how long until the picture
    /// that holds it shows, and the memory it keeps, with New ink on and off.
    func test37_InkEngineSurfaces() throws {
        let was = NewInkSetting.isOn()
        defer { UserDefaults.standard.set(was, forKey: NewInkSetting.defaultsKey) }
        let host = try StressWindow()
        var result = InkEngineResult(tool: "engine.surfaces", title: "Ink engine, class view", began: Date())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ep228-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let size = StudentMirrorFixture.pageSize
        let session = try StudentMirrorFixture.session(.student, pages: 1, root: root)
        let ink = PKDrawing(strokes: InkEngineSynthetic.page(strokes: 300, size: size))
        let added = InkEngineSynthetic.page(strokes: 24, size: size)
        for newInk in [false, true, false, true] {
            UserDefaults.standard.set(newInk, forKey: NewInkSetting.defaultsKey)
            let name = newInk ? "newInk" : "pencilKit", before = InkEngineMemory.footprintBytes() ?? 0
            let view = StudentPageDrawingView(frame: CGRect(origin: .zero, size: StressGate.projector))
            view.traitOverrides.displayScale = 1
            host.view.addSubview(view)
            // The main thread's own time, and how long the class waits for the picture.
            var landing = InkEngineSeries(), ready = InkEngineSeries(), late = 0
            session.update(ink, page: 0)
            for n in 0...added.count {
                if n > 0 { session.update(PKDrawing(strokes: ink.strokes + added.prefix(n)), page: 0) }
                let snapshot = try StudentPageSnapshot(session: session, pageIndex: 0, canvasSize: size)
                let began = CACurrentMediaTime()
                view.update(snapshot, framing: .fullPage)
                view.layoutIfNeeded()
                CATransaction.flush()
                // The first also draws the page's paper.
                if n > 0 { landing.add((CACurrentMediaTime() - began) * 1000) }
                while !view.showsNewestInk, CACurrentMediaTime() - began < 5 { StressPage.pump(0.001); view.layoutIfNeeded() }
                if !view.showsNewestInk { late += 1 }
                if n > 0 { ready.add((CACurrentMediaTime() - began) * 1000) }
                StressPage.pump(0.02)
            }
            let shown = InkEngineMemory.footprintBytes() ?? 0
            view.removeFromSuperview()
            result.check("every picture came, \(name)", late == 0, "\(late) of \(added.count + 1) did not")
            // The first round of each also warms up what the second finds ready; the second is reported.
            result.metrics["classView_\(name)_P50Ms"] = landing.p50
            result.metrics["classView_\(name)_MaxMs"] = landing.max
            result.metrics["classViewReady_\(name)_P50Ms"] = ready.p50
            result.metrics["classViewReady_\(name)_MaxMs"] = ready.max
            result.metrics["classView_\(name)_MB"] = InkEngineMemory.megabytes(shown > before ? shown - before : 0)
        }
        for (name, title) in [("newInk", "new ink"), ("pencilKit", "today's")] {
            result.report("class view after a stroke, main thread, median, \(title)", result.metrics["classView_\(name)_P50Ms"], unit: "ms")
            result.report("class view after a stroke, main thread, longest, \(title)", result.metrics["classView_\(name)_MaxMs"], unit: "ms")
            result.report("class view after a stroke, picture shown, median, \(title)", result.metrics["classViewReady_\(name)_P50Ms"], unit: "ms")
            result.report("class view after a stroke, picture shown, longest, \(title)", result.metrics["classViewReady_\(name)_MaxMs"], unit: "ms")
            result.report("memory for the class view, \(title)", result.metrics["classView_\(name)_MB"], unit: "MB")
        }
        result.notes.append("the page held \(ink.strokes.count) strokes; the class view was \(Int(StressGate.projector.width)) by \(Int(StressGate.projector.height)) pixels")
        result.record()
        host.close()
    }
}

// MARK: - The engine's page on screen

/// A window over the app's, the size of the stress page's.
@MainActor
class StressWindow {
    let window: UIWindow
    var view: UIView { window.rootViewController!.view }

    init() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication })
        window = UIWindow(windowScene: scene)
        window.frame = StressGate.windowFrame(in: scene.coordinateSpace.bounds)
        window.rootViewController = UIViewController()
        window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 1)
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
    }
}

/// The engine's writing surface filling a window, a stand-in Pencil for it, and the main thread's frame gaps.
@MainActor
final class InkEngineStage: StressWindow {
    let canvas: InkEngineCanvas
    /// The strokes on the page before the scenario.
    let loaded: Int
    let began = Date()
    private var frames = InkEngineFrameClock()
    private var link: CADisplayLink?
    var frameGaps: InkEngineSeries { frames.gaps }
    /// When the longest gap between frames began, in seconds from the first frame.
    var longestGapAt: Double? {
        zip(frames.times, frames.times.dropFirst()).max { $0.1 - $0.0 < $1.1 - $1.0 }.map { $0.0 - frames.times[0] }
    }

    init(strokes: [PKStroke]) throws {
        canvas = InkEngineCanvas(page: InkEnginePage(size: InkEngineSynthetic.a3), renderer: try InkEngineRenderer())
        loaded = strokes.count
        try super.init()
        canvas.frame = view.bounds
        view.addSubview(canvas)
        canvas.load(strokes)
        StressPage.pump(0.5)
        canvas.resetNumbers()
        // As the PencilKit scenarios' sampler asks for frames.
        let link = CADisplayLink(target: StressFrames { [weak self] in self?.frames.frame(at: CACurrentMediaTime()) },
                                 selector: #selector(StressFrames.frame))
        let fastest = Float(UIScreen.main.maximumFramesPerSecond)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: fastest, preferred: fastest)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    override func close() {
        link?.invalidate()
        canvas.removeFromSuperview()
        super.close()
    }

    /// One Pencil stroke along `samples` (page points), at the Pencil's rate in events of two, as `StressPencil` gives them.
    func pen(_ samples: [CGPoint]) {
        guard let first = samples.first else { return }
        func place(_ p: CGPoint) -> CGPoint {
            canvas.convert(CGPoint(x: canvas.offset.x + p.x * canvas.zoom, y: canvas.offset.y + p.y * canvas.zoom), to: nil)
        }
        let recognizer = canvas.inkRecognizer
        let touch = PencilTouchStub(window: window, view: canvas, at: place(first))
        recognizer.touchesBegan([touch], with: PencilEventStub(touch))
        var next = CACurrentMediaTime()
        for (k, p) in samples.dropFirst().enumerated() {
            next += 1 / StressPencil.sampleRate
            touch.point = place(p)
            touch.time = ProcessInfo.processInfo.systemUptime
            touch.stubPhase = .moved
            recognizer.touchesMoved([touch], with: PencilEventStub(touch))
            guard k % 2 == 0 else { continue }
            RunLoop.main.run(mode: .default, before: Date())
            while CACurrentMediaTime() < next {
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: max(0, min(next - CACurrentMediaTime(), 0.002))))
            }
            if CACurrentMediaTime() - next > 0.05 { next = CACurrentMediaTime() }
        }
        touch.time = ProcessInfo.processInfo.systemUptime
        touch.stubPhase = .ended
        recognizer.touchesEnded([touch], with: PencilEventStub(touch))
        // UIKit resets a recogniser once its touch has ended; a stand-in touch never goes through UIKit.
        recognizer.reset()
        RunLoop.main.run(mode: .default, before: Date())
    }
}

/// PencilKit's own canvas over the engine's page and strokes.
@MainActor
final class PencilKitZoomStage: StressWindow {
    private let canvas: PKCanvasView

    init(strokes: [PKStroke]) throws {
        canvas = Self.canvas(strokes, frame: .zero)
        try super.init()
        Self.fit(canvas, in: view.bounds)
        view.addSubview(canvas)
        StressPage.pump(0.8)
    }

    static func canvas(_ strokes: [PKStroke], frame: CGRect) -> PKCanvasView {
        let canvas = PKCanvasView(frame: frame)
        canvas.drawingPolicy = .pencilOnly
        canvas.overrideUserInterfaceStyle = .light
        canvas.drawing = PKDrawing(strokes: strokes)
        canvas.contentSize = InkEngineSynthetic.a3
        if frame.width > 0 { fit(canvas, in: frame) }
        return canvas
    }

    private static func fit(_ canvas: PKCanvasView, in frame: CGRect) {
        canvas.frame = frame
        let fit = frame.width / InkEngineSynthetic.a3.width
        canvas.minimumZoomScale = fit
        canvas.maximumZoomScale = fit * 8
        canvas.zoomScale = fit
    }

    /// The zoom `InkEngineCanvas.runPinchTest` makes, a step on every display frame, and when those frames came.
    func pinch(factor: CGFloat, duration: CFTimeInterval) -> InkEngineFrameClock {
        var clock = InkEngineFrameClock()
        let start = CACurrentMediaTime(), fit = canvas.minimumZoomScale
        let link = CADisplayLink(target: StressFrames { [canvas] in
            let now = CACurrentMediaTime(), t = min(1, (now - start) / duration)
            let eased = 0.5 - 0.5 * cos(.pi * (t < 0.5 ? t * 2 : (1 - t) * 2))
            canvas.zoomScale = fit * pow(factor, eased)
            clock.frame(at: now)
        }, selector: #selector(StressFrames.frame))
        let fastest = Float(UIScreen.main.maximumFramesPerSecond)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: fastest, preferred: fastest)
        link.add(to: .main, forMode: .common)
        StressPage.pump(duration)
        link.invalidate()
        return clock
    }

    override func close() {
        canvas.removeFromSuperview()
        super.close()
    }
}

private final class StressFrames: NSObject {
    private let body: () -> Void
    init(_ body: @escaping () -> Void) { self.body = body }
    @objc func frame() { body() }
}

// MARK: - The engine's results

/// One engine scenario's readings and checks, recorded in the stress summary.
@MainActor
private struct InkEngineResult {
    let tool: String
    let title: String
    let began: Date
    var metrics: [String: Double] = [:]
    var notes: [String] = []
    private var checks: [StressCheck] = []
    private var readings: [StressReading] = []

    init(tool: String, title: String, began: Date) { self.tool = tool; self.title = title; self.began = began }

    mutating func check(_ name: String, _ passed: Bool, _ detail: String, advisory: Bool = false) {
        checks.append(StressCheck(name: name, passed: passed, detail: detail, advisory: advisory ? true : nil))
        if !advisory { XCTAssertTrue(passed, "\(tool): \(name): \(detail)") }
    }

    /// A pass mark on a series' 95th percentile.
    mutating func passMark(_ name: String, _ series: InkEngineSeries, atMost mark: Double) {
        let passed = series.p95.map { $0 <= mark } ?? false
        readings.append(StressReading(name: "\(name), p50 / p95 / max", value: series.summary, passMark: String(format: "p95 at most %g ms", mark), passed: passed))
        check("\(name) within its pass mark", passed, "\(series.summary), pass mark p95 \(String(format: "%g", mark)) ms", advisory: StressGate.isSimulator)
    }

    mutating func passMark(_ name: String, _ value: Double?, unit: String, atMost: Double? = nil, atLeast: Double? = nil) {
        let passed = value.map { v in (atMost.map { v <= $0 } ?? true) && (atLeast.map { v >= $0 } ?? true) } ?? false
        let mark = atMost.map { String(format: "at most %g %@", $0, unit) } ?? atLeast.map { String(format: "at least %g %@", $0, unit) } ?? "-"
        let shown = value.map { String(format: "%.1f %@", $0, unit) } ?? "-"
        readings.append(StressReading(name: name, value: shown, passMark: mark, passed: passed))
        check("\(name) within its pass mark", passed, "\(shown), pass mark \(mark)", advisory: StressGate.isSimulator)
    }

    mutating func look(_ name: String, _ look: InkEngineLookResult) {
        let passed = look.share <= InkEnginePassMarks.lookShare
        readings.append(StressReading(name: "look, \(name)", value: String(format: "%.2f%% of inked pixels differ", look.share * 100),
                                      passMark: String(format: "at most %g%%", InkEnginePassMarks.lookShare * 100), passed: passed))
        check("\(name) looks like PencilKit's", passed, look.description)
    }

    /// A series with no pass mark; `target` is a time its 95th percentile is hoped to keep to, shown and not failed on.
    mutating func report(_ name: String, _ series: InkEngineSeries, target: Double? = nil) {
        readings.append(StressReading(name: "\(name), p50 / p95 / max", value: series.summary,
                                      passMark: target.map { String(format: "target: p95 at most %g ms", $0) } ?? "-",
                                      passed: target.flatMap { target in series.p95.map { $0 <= target } }))
    }

    mutating func report(_ name: String, _ value: Double?, unit: String) {
        readings.append(StressReading(name: name, value: value.map { String(format: "%.1f %@", $0, unit) } ?? "-", passMark: "-", passed: nil))
    }

    /// The main thread's frame gaps, held to the bound the PencilKit scenarios are held to.
    mutating func frames(_ stage: InkEngineStage) {
        let gaps = stage.frameGaps
        metrics["longestFrameGapMs"] = gaps.max
        metrics["longestFrameGapAtS"] = stage.longestGapAt
        metrics["frameGapP95Ms"] = gaps.p95
        metrics["frames"] = Double(gaps.count + 1)
        let worst = gaps.max ?? .infinity
        check("the main thread never stalls", worst <= StressBounds.longestFrameGap * 1000,
              "frame gaps \(gaps.summary), the longest at \(String(format: "%.2f", stage.longestGapAt ?? 0)) s of \(String(format: "%.1f", (stage.frameGaps.values.reduce(0, +)) / 1000)) s")
    }

    func record() {
        StressRun.record(StressToolResult(tool: tool, title: title, passed: checks.allSatisfy(\.holds), checks: checks, metrics: metrics,
                                          hiddenRuns: [], notes: notes, evidence: [], durationSeconds: Date().timeIntervalSince(began),
                                          readings: readings))
    }
}
#endif
