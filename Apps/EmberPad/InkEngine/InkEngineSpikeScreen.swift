#if DEBUG && os(iOS)
import PencilKit
import SwiftUI

/// EP223 stage 0: the ink engine spike on the Device checks screen (Debug builds only). An A3 page of synthetic ink
/// the Pencil can write on, pinch and erase, drawn by the engine, with the numbers the spike is judged on, and a side
/// by side of PencilKit's picture and the engine's of the same strokes.
@MainActor
final class InkEngineSpikeModel: ObservableObject {
    let canvas: InkEngineCanvas?
    let failure: String?
    /// The process's footprint before the engine was made: the screen's own baseline. The stress test measures
    /// against a PDF-only page instead (`DeviceDrawingStressTests.test34_InkEngineMemory`).
    let baselineBytes: UInt64

    @Published var tool: InkEngineCanvas.Tool = .pen { didSet { canvas?.tool = tool } }
    @Published var penWidth: CGFloat = 2.5 { didSet { canvas?.penWidth = penWidth } }
    @Published var synthetic = 1600 { didSet { loadSynthetic() } }
    @Published var lowLatency = true { didSet { canvas?.lowLatency = lowLatency } }
    @Published private(set) var readings: [InkEngineReading] = []
    @Published private(set) var details: [String] = []
    @Published private(set) var pinchTestRunning = false

    static let syntheticCounts = [0, 800, 1600, 3200]

    init() {
        baselineBytes = InkEngineMemory.footprintBytes() ?? 0
        do {
            let renderer = try InkEngineRenderer()
            canvas = InkEngineCanvas(page: InkEnginePage(size: InkEngineSynthetic.a3), renderer: renderer)
            failure = nil
        } catch {
            canvas = nil
            failure = "The engine could not start: \(error)"
        }
        canvas?.onNumbers = { [weak self] in self?.refresh() }
        loadSynthetic()
    }

    func loadSynthetic() {
        canvas?.load(InkEngineSynthetic.page(strokes: synthetic))
        canvas?.resetNumbers()
        refresh()
    }

    func runPinchTest() {
        guard let canvas, !canvas.isRunningPinchTest else { return }
        pinchTestRunning = true
        canvas.runPinchTest { [weak self] in
            self?.pinchTestRunning = false
            self?.refresh()
        }
    }

    func refresh() {
        guard let canvas else { return }
        let footprint = InkEngineMemory.footprintBytes() ?? 0
        let above = footprint > baselineBytes ? InkEngineMemory.megabytes(footprint - baselineBytes) : 0
        readings = [
            InkEngineReading(name: "Pen to ink, p95", value: canvas.ledger.penToInk.p95, unit: "ms",
                             passMark: InkEnginePassMarks.penToInkP95Ms, atMost: true),
            InkEngineReading(name: "Visible-screen redraw, p95 (GPU)", value: canvas.redrawGPU.p95, unit: "ms",
                             passMark: InkEnginePassMarks.redrawMs, atMost: true),
            InkEngineReading(name: "Pinch", value: canvas.pinchClock.fps, unit: "fps",
                             passMark: InkEnginePassMarks.pinchFPS, atMost: false),
            InkEngineReading(name: "Memory above this screen's start", value: above, unit: "MB",
                             passMark: InkEnginePassMarks.memoryAboveBaselineMB, atMost: true),
        ]
        details = [
            "Pen to ink: \(canvas.ledger.penToInk.summary)",
            "Pen to GPU done: \(canvas.ledger.penToGPU.summary)"
                + (canvas.ledger.framesWithoutPresentTime > 0
                    ? " (\(canvas.ledger.framesWithoutPresentTime) frames had no present time)" : ""),
            "Redraw GPU: \(canvas.redrawGPU.summary)",
            "Redraw CPU (find and encode): \(canvas.redrawCPU.summary)",
            "Pinch frame gaps: \(canvas.pinchClock.gaps.summary); redraw while pinching: \(canvas.pinchRedraw.summary)",
            String(format: "Memory: footprint %.0f MB, engine GPU buffers %.1f MB",
                   InkEngineMemory.megabytes(footprint), Double(canvas.gpuBytes) / 1_048_576),
            "Page: \(canvas.strokeCount) strokes, \(canvas.piecesDrawn) pieces in the last frame",
        ]
    }
}

struct InkEngineSpikeScreen: View {
    @StateObject private var model = InkEngineSpikeModel()
    @State private var showSideBySide = false

    var body: some View {
        VStack(spacing: 0) {
            controls
            if let canvas = model.canvas {
                InkEngineCanvasHost(canvas: canvas)
                    .overlay(alignment: .topLeading) { numbers }
            } else {
                Text(model.failure ?? "No engine").padding()
                Spacer()
            }
        }
        .navigationTitle("Ink engine spike (EP223)")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showSideBySide) {
            if let canvas = model.canvas {
                InkEngineSideBySide(renderer: canvas.renderer, written: canvas.writtenStrokes)
            }
        }
    }

    private var controls: some View {
        VStack(spacing: 8) {
            HStack {
                Picker("Tool", selection: $model.tool) {
                    Text("Pen").tag(InkEngineCanvas.Tool.pen)
                    Text("Highlighter").tag(InkEngineCanvas.Tool.highlighter)
                    Text("Eraser").tag(InkEngineCanvas.Tool.eraser)
                }.pickerStyle(.segmented).frame(maxWidth: 320)
                Picker("Pen width", selection: $model.penWidth) {
                    ForEach(Theme.penWidths, id: \.self) { Text(String(format: "%g", $0)).tag($0) }
                }.pickerStyle(.segmented).frame(maxWidth: 160)
                Picker("Synthetic ink", selection: $model.synthetic) {
                    ForEach(InkEngineSpikeModel.syntheticCounts, id: \.self) { Text("\($0) strokes").tag($0) }
                }
            }
            HStack(spacing: 16) {
                Button(model.pinchTestRunning ? "Pinching…" : "Run pinch test") { model.runPinchTest() }
                    .disabled(model.pinchTestRunning)
                Button("Reset numbers") { model.canvas?.resetNumbers() }
                Button("Undo") { model.canvas?.undoLast() }
                Button("Clear") { model.canvas?.clear(); model.refresh() }
                Button("Fit") { model.canvas?.fit() }
                Toggle("Low latency", isOn: $model.lowLatency).fixedSize()
                Button("Side by side") { showSideBySide = true }
            }
            .buttonStyle(.bordered)
        }
        .padding(8)
        .background(.bar)
    }

    private var numbers: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(model.readings, id: \.name) { reading in
                HStack(spacing: 6) {
                    Circle().fill(reading.passed.map { $0 ? Color.green : Color.red } ?? Color.gray)
                        .frame(width: 8, height: 8)
                    Text("\(reading.name): \(reading.text)")
                }
            }
            ForEach(model.details, id: \.self) { Text($0).foregroundStyle(.secondary) }
        }
        .font(.caption.monospacedDigit())
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .padding(8)
        .allowsHitTesting(false)
    }
}

/// The canvas in SwiftUI.
struct InkEngineCanvasHost: UIViewRepresentable {
    let canvas: InkEngineCanvas
    func makeUIView(context: Context) -> InkEngineCanvas { canvas }
    func updateUIView(_ view: InkEngineCanvas, context: Context) {}
}

/// PencilKit's picture beside the engine's for the same strokes, with where they differ (red: only the engine
/// inks; blue: only PencilKit) and the look's number.
struct InkEngineSideBySide: View {
    let renderer: InkEngineRenderer
    let written: [PKStroke]
    @State private var source = 0
    @State private var scale: CGFloat = InkEngineLook.scale
    @Environment(\.dismiss) private var dismiss

    private var strokes: (strokes: [PKStroke], rect: CGRect) {
        switch source {
        case 1:
            let highlights = (0..<4).map { k in
                InkEngineSynthetic.highlightStroke(from: CGPoint(x: 20, y: 30 + CGFloat(k) * 50),
                                                   to: CGPoint(x: 380, y: 34 + CGFloat(k) * 50),
                                                   azimuth: [-0.6, 0, 0.8, 1.57][k], date: Date())
            }
            return (highlights, CGRect(x: 0, y: 0, width: 400, height: 220))
        case 2:
            let bounds = written.reduce(CGRect.null) { $0.union($1.renderBounds) }
            return (written, bounds.isNull ? .zero : bounds.insetBy(dx: -4, dy: -4).integral)
        default:
            return (InkEngineSynthetic.penSampler(), InkEngineSynthetic.samplerRect)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Picker("Strokes", selection: $source) {
                    Text("Pen sampler").tag(0)
                    Text("Highlighter").tag(1)
                    Text("What you wrote").tag(2)
                }.pickerStyle(.segmented)
                Picker("Pixels a point", selection: $scale) {
                    Text("2x").tag(CGFloat(2))
                    Text("4x").tag(CGFloat(4))
                }.pickerStyle(.segmented).frame(maxWidth: 200)
                let (strokes, rect) = self.strokes
                if rect.width > 0, let measured = InkEngineLook.measure(strokes, rect: rect, scale: scale, renderer: renderer) {
                    let width = Int((rect.width * scale).rounded()), height = Int((rect.height * scale).rounded())
                    Text("Look: \(measured.result.description) (pass: at most \(Int(InkEnginePassMarks.lookShare * 100))%)")
                        .font(.callout.monospacedDigit())
                    ScrollView([.horizontal, .vertical]) {
                        VStack(alignment: .leading, spacing: 8) {
                            picture("PencilKit", measured.pencilKit, width, height)
                            picture("Engine", measured.engine, width, height)
                            picture("Difference", InkEngineLook.differencePixels(measured.engine, measured.pencilKit),
                                    width, height)
                        }
                    }
                } else {
                    Text("Write something on the engine's page first.").foregroundStyle(.secondary)
                    Spacer()
                }
            }
            .padding()
            .navigationTitle("PencilKit beside the engine")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }

    private func picture(_ title: String, _ pixels: [UInt8], _ width: Int, _ height: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            if let image = InkEngineLook.image(pixels, width: width, height: height) {
                Image(decorative: image, scale: scale)
                    .background(Color.white)
                    .border(Color.secondary.opacity(0.3))
            }
        }
    }
}
#endif
