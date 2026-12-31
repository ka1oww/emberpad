#if DEBUG
import PencilKit
import UIKit
import XCTest
@testable import EmberPad

/// EP227: synthetic ink in every form the app saves, for judging the engine's ink beside PencilKit's: each pen and
/// highlighter width and colour, ink the partial eraser cut (by PencilKit's own eraser), filled shapes, ink moved,
/// resized, turned and recoloured, and pages turned a quarter at a time. Every sample is sent through
/// `PKDrawing.dataRepresentation()` first, because that is what a saved page holds. Nothing here comes from a real page.
@MainActor
struct InkEngineSampleSet {
    struct Sample {
        var name: String
        var drawing: PKDrawing
        var rect: CGRect
    }

    private let date = Date(timeIntervalSince1970: 1_766_000_000)
    private(set) var samples: [Sample] = []

    static let penColors = ToolSettings.defaultPenColors
    static let highlighterColors = ToolSettings.defaultHighlighterColors

    init(erasing canvas: InkEngineEraserCanvas) throws {
        for (index, width) in Theme.penWidths.enumerated() {
            for hex in Self.penColors { try add("pen \(["thin", "middle", "thick"][index]) \(hex)", word(width: width, hex: hex)) }
            try add("pen \(["thin", "middle", "thick"][index]) lines", lines(width: width))
            try add("pen \(["thin", "middle", "thick"][index]) tight curves", curls(width: width))
            try add("pen \(["thin", "middle", "thick"][index]) blunt, pressed", pressed(width: width))
        }
        for (index, width) in Theme.highlighterWidths.enumerated() {
            for hex in Self.highlighterColors {
                try add("highlighter \(["thin", "middle", "thick"][index]) \(hex)", highlights(width: width, hex: hex))
            }
        }
        for hex in Self.highlighterColors { try add("highlighter \(hex) over and under pen", mixed(hex: hex)) }
        try add("dots of a single point", Theme.penWidths.enumerated().flatMap { n, width in
            (0..<4).map { InkEngineSynthetic.penStroke([CGPoint(x: 20 + CGFloat($0) * 9, y: 20 + CGFloat(n) * 12)], width: width * 2, date: date) }
        })
        try add("shapes, outlines", shapes(fill: false))
        for hex in Self.penColors { try add("shapes, filled \(hex)", shapes(fill: true, hex: hex)) }
        try add("shapes, filled, overlapping", overlapping())

        // PencilKit's own partial eraser, at each size.
        for (index, size) in Theme.eraserSizes.enumerated() {
            let name = ["small", "medium", "large"][index]
            let pen = word(width: 4, hex: "000000") + lines(width: 2.5).map { moved($0, 0, 80) }
            try add("erased \(name), pen", canvas.erase(pen, along: [[CGPoint(x: 30, y: 10), CGPoint(x: 70, y: 130)], [CGPoint(x: 120, y: 20), CGPoint(x: 200, y: 105)]], width: size))
            try add("erased \(name), highlighter", canvas.erase(highlights(width: 19.6, hex: "FFFF82"), along: [[CGPoint(x: 60, y: 0), CGPoint(x: 80, y: 260)]], width: size))
            try add("erased \(name), filled shapes", canvas.erase(shapes(fill: true), along: [[CGPoint(x: 10, y: 40), CGPoint(x: 330, y: 60)]], width: size))
        }
        let cut = canvas.erase(word(width: 4, hex: "1E3A8A") + shapes(fill: true).map { moved($0, 0, 60) } + highlights(width: 8, hex: "00FF00").map { moved($0, 0, 160) },
                               along: [[CGPoint(x: 40, y: 0), CGPoint(x: 90, y: 260)], [CGPoint(x: 150, y: 260), CGPoint(x: 170, y: 20)]], width: 25)
        try add("erased, every kind", cut)
        let everything = word(width: 4, hex: "000000") + shapes(fill: true).map { moved($0, 0, 60) } + highlights(width: 8, hex: "FFFF82").map { moved($0, 0, 160) }
        for (name, strokes) in [("", everything), ("erased, ", cut)] {
            try add(name + "moved", strokes.map { moved($0, 33.3, 12.7) })
            try add(name + "resized to half", transformed(strokes, CGAffineTransform(scaleX: 0.5, y: 0.5)))
            try add(name + "resized to double", transformed(strokes, CGAffineTransform(scaleX: 2, y: 2)))
            try add(name + "turned 30 degrees", transformed(strokes, CGAffineTransform(rotationAngle: .pi / 6)))
            for turns in 1...3 {
                let page = CGSize(width: 420, height: 460)
                try add(name + "page turned \(turns)", Array(PKDrawing(strokes: strokes).transformed(using: PageInkRotation.transform(quarterTurns: turns, unturned: page)).strokes))
            }
        }
        // Moved first and erased after, so the cut is made in a stroke that already carries a transform.
        try add("resized, then erased", canvas.erase(transformed(everything, CGAffineTransform(scaleX: 1.4, y: 1.4)),
                                                      along: [[CGPoint(x: 40, y: 0), CGPoint(x: 120, y: 360)]], width: 25))
        try add("recoloured", Array(SelectionEdit.recolored(PKDrawing(strokes: everything), indices: Array(everything.indices), color: color("B23A2E")).strokes))
        try add("a page of writing", InkEngineSynthetic.page(strokes: 160, size: CGSize(width: 400, height: 300)))
    }

    private mutating func add(_ name: String, _ strokes: [PKStroke]) throws {
        let saved = try PKDrawing(data: PKDrawing(strokes: strokes).dataRepresentation())
        samples.append(Sample(name: name, drawing: saved, rect: saved.bounds.insetBy(dx: -6, dy: -6).integral))
    }

    // MARK: The ink

    private func color(_ hex: String) -> UIColor { UIColor(emberHex: hex)! }

    func word(width: CGFloat, hex: String) -> [PKStroke] {
        var random = InkEngineSynthetic.Random(state: 41), out: [PKStroke] = []
        var x: CGFloat = 12
        for k in 0..<16 {
            if k == 8 { x = 12 }
            let w = 8 + random.next() * 6
            out.append(InkEngineSynthetic.penStroke(InkEngineSynthetic.letter(at: CGPoint(x: x, y: k < 8 ? 30 : 60), width: w, random: &random),
                                                    width: width, color: color(hex), date: date.addingTimeInterval(Double(k))))
            x += w + 8
        }
        // A dot and a decimal point.
        out.append(InkEngineSynthetic.penStroke([CGPoint(x: x + 8, y: 56), CGPoint(x: x + 8.4, y: 56.3)], width: width, color: color(hex), date: date))
        out.append(InkEngineSynthetic.penStroke([CGPoint(x: x + 16, y: 56), CGPoint(x: x + 16, y: 56)], width: width, color: color(hex), date: date))
        return out
    }

    func lines(width: CGFloat) -> [PKStroke] {
        (0..<12).map { k in
            let angle = CGFloat(k) * .pi / 12, c = CGPoint(x: 24 + CGFloat(k % 6) * 34, y: 24 + CGFloat(k / 6) * 34)
            return InkEngineSynthetic.penStroke((0...30).map { i in
                let t = CGFloat(i) - 15
                return CGPoint(x: c.x + t * cos(angle), y: c.y + t * sin(angle))
            }, width: width, date: date)
        }
    }

    /// Loops, cusps and hairpins of 1 to 4 points' radius: where stage 0's engine left nicks.
    func curls(width: CGFloat) -> [PKStroke] {
        var out: [PKStroke] = []
        for (row, radius) in [1, 1.6, 2.5, 4].enumerated() as EnumeratedSequence<[CGFloat]> {
            let y = 20 + CGFloat(row) * 24
            // A spring of loops.
            out.append(InkEngineSynthetic.penStroke((0...140).map { i in
                let t = CGFloat(i) / 140 * 8 * .pi
                return CGPoint(x: 16 + t * 2 + radius * cos(t), y: y + radius * sin(t))
            }, width: width, date: date))
            // Hairpins.
            out.append(InkEngineSynthetic.penStroke((0...160).map { i in
                let t = CGFloat(i) / 160 * 6 * .pi
                return CGPoint(x: 90 + t * radius * 0.6, y: y + 8 * sin(t))
            }, width: width, date: date))
            // A sharp corner, written fast.
            out.append(InkEngineSynthetic.penStroke([CGPoint(x: 150, y: y + 7), CGPoint(x: 153, y: y), CGPoint(x: 156, y: y - 7), CGPoint(x: 159, y: y),
                                                     CGPoint(x: 162, y: y + 7), CGPoint(x: 165, y: y), CGPoint(x: 168, y: y - 7)], width: width, date: date))
        }
        return out
    }

    /// Other pen settings the app offers: blunt tips, full pressure sensitivity, stabilised, pressed and light.
    func pressed(width: CGFloat) -> [PKStroke] {
        var out: [PKStroke] = []
        for (row, setting) in [(0.0, 1.0, 0.0), (1, 1, 0), (0.5, 0.5, 1)].enumerated() {
            for (column, force) in [0.3, 1, 3].enumerated() as EnumeratedSequence<[CGFloat]> {
                var random = InkEngineSynthetic.Random(state: UInt64(7 + row))
                let path = InkEngineSynthetic.letter(at: CGPoint(x: 16 + CGFloat(column) * 40, y: 30 + CGFloat(row) * 30), width: 20, random: &random)
                let points = path.enumerated().map { k, p in
                    PKStrokePoint(location: p, timeOffset: Double(k) / 240, size: CGSize(width: 3, height: 3), opacity: 1,
                                  force: force * (0.6 + 0.8 * CGFloat(k) / CGFloat(path.count)), azimuth: 0.7, altitude: 1)
                }
                out.append(PenFeel.stroke(points, color: .black, settings: PenFeelSettings(tipSharpness: setting.0, pressureSensitivity: setting.1, stabilisation: setting.2),
                                          toolWidth: width, lifted: true, creationDate: date))
            }
        }
        return out
    }

    func highlights(width: CGFloat, hex: String) -> [PKStroke] {
        let ink = color(hex).withAlphaComponent(Theme.highlighterDefaultOpacity)
        return [InkEngineSynthetic.highlightStroke(from: CGPoint(x: 20, y: 20), to: CGPoint(x: 140, y: 21), width: width, color: ink, date: date),
                InkEngineSynthetic.highlightStroke(from: CGPoint(x: 20, y: 50), to: CGPoint(x: 90, y: 100), width: width, color: ink, date: date),
                InkEngineSynthetic.highlightStroke(from: CGPoint(x: 130, y: 45), to: CGPoint(x: 131, y: 105), width: width, color: ink, date: date),
                InkEngineSynthetic.highlightStroke((0...160).map { k in
                    let t = CGFloat(k) / 160 * 2 * .pi
                    return CGPoint(x: 80 + 50 * sin(2 * t), y: 160 + 30 * sin(t))
                }, width: width, color: ink, date: date)]
    }

    func mixed(hex: String) -> [PKStroke] {
        let ink = color(hex).withAlphaComponent(Theme.highlighterDefaultOpacity)
        func band(_ y: CGFloat) -> PKStroke {
            InkEngineSynthetic.highlightStroke(from: CGPoint(x: 10, y: y), to: CGPoint(x: 150, y: y + 1), width: 19.6, color: ink, date: date)
        }
        var out: [PKStroke] = []
        for (n, pen) in Self.penColors.enumerated() { out += word(width: 4, hex: pen).map { moved($0, 0, CGFloat(n) * 70) } }
        for n in 0..<3 { out.append(band(26 + CGFloat(n) * 70)); out.append(band(52 + CGFloat(n) * 70)) }
        // Written over the highlight.
        out += word(width: 4, hex: "B23A2E").map { moved($0, 4, 8) }
        return out
    }

    func shapes(fill: Bool, hex: String = "000000") -> [PKStroke] {
        let shapes: [InkShape] = [
            .polygon(kind: .rectangle, vertices: [CGPoint(x: 14, y: 14), CGPoint(x: 80, y: 14), CGPoint(x: 80, y: 60), CGPoint(x: 14, y: 60)]),
            .polygon(kind: .triangle, vertices: [CGPoint(x: 130, y: 12), CGPoint(x: 165, y: 64), CGPoint(x: 95, y: 64)]),
            .ellipse(kind: .ellipse, center: CGPoint(x: 220, y: 40), radii: CGSize(width: 40, height: 22), angle: 0.4),
            .polygon(kind: .polygon, vertices: (0..<6).map { CGPoint(x: 300 + 26 * cos(CGFloat($0) * .pi / 3), y: 40 + 26 * sin(CGFloat($0) * .pi / 3)) }),
            .line(start: CGPoint(x: 20, y: 80), end: CGPoint(x: 140, y: 90)),
            .arrow(tail: CGPoint(x: 160, y: 85), tip: CGPoint(x: 240, y: 80), head: 10),
            .curve(start: CGPoint(x: 260, y: 90), control1: CGPoint(x: 280, y: 70), control2: CGPoint(x: 300, y: 110), end: CGPoint(x: 330, y: 80))]
        return shapes.enumerated().flatMap { n, shape in
            ShapeInk.strokes(for: shape, color: color(hex), penWidth: Theme.penWidths[n % 3], fill: fill, creationDate: date, randomSeed: 0)
        }
    }

    func overlapping() -> [PKStroke] {
        (0..<4).flatMap { n in
            ShapeInk.strokes(for: .ellipse(kind: .circle, center: CGPoint(x: 50 + CGFloat(n) * 24, y: 50 + CGFloat(n % 2) * 20),
                                           radii: CGSize(width: 34, height: 34), angle: 0),
                             color: color(Self.penColors[n % 3]), penWidth: 2.5, fill: true, creationDate: date, randomSeed: 0)
        }
    }

    // MARK: Moving it

    func moved(_ stroke: PKStroke, _ x: CGFloat, _ y: CGFloat) -> PKStroke {
        var stroke = stroke
        stroke.transform = stroke.transform.concatenating(CGAffineTransform(translationX: x, y: y))
        return stroke
    }

    /// As the lasso's box moves and resizes strokes (`SelectionEdit.transformed`).
    func transformed(_ strokes: [PKStroke], _ transform: CGAffineTransform) -> [PKStroke] {
        let drawing = PKDrawing(strokes: strokes)
        return Array(SelectionEdit.transformed(drawing, indices: Array(strokes.indices), by: transform).strokes)
    }
}

/// A canvas on which PencilKit's own partial eraser is swept with a stand-in Pencil, so the masks it leaves are real ones.
@MainActor
final class InkEngineEraserCanvas {
    private let window: UIWindow
    private let canvas: PKCanvasView

    init() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication })
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 800, height: 700)
        canvas = PKCanvasView(frame: window.bounds)
        canvas.drawingPolicy = .pencilOnly
        canvas.overrideUserInterfaceStyle = .light
        let root = UIViewController()
        root.view.addSubview(canvas)
        window.rootViewController = root
        window.isHidden = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    }

    func close() { window.isHidden = true }

    /// What PencilKit itself records and saves for `paths` written one after another with `tool`: highlights written in one
    /// go do not darken where they cross, which nothing public about the strokes says.
    func write(_ paths: [[CGPoint]], with tool: PKTool) throws -> PKDrawing {
        canvas.drawing = PKDrawing()
        canvas.tool = tool
        sweep(paths)
        return try PKDrawing(data: canvas.drawing.dataRepresentation())
    }

    /// `strokes` after the partial eraser, `width` across, has swept along each of `paths`.
    func erase(_ strokes: [PKStroke], along paths: [[CGPoint]], width: CGFloat) -> [PKStroke] {
        canvas.drawing = PKDrawing(strokes: strokes)
        canvas.tool = PKEraserTool(.fixedWidthBitmap, width: width)
        sweep(paths)
        return Array(canvas.drawing.strokes)
    }

    /// What writing or erasing changes. Two drawings read from a canvas are not equal even when nothing has.
    private static func shape(of drawing: PKDrawing) -> [[CGRect]] {
        drawing.strokes.map { [$0.renderBounds, $0.mask?.bounds ?? .null] }
    }

    private func sweep(_ paths: [[CGPoint]]) {
        for path in paths {
            let before = Self.shape(of: canvas.drawing)
            var pencil = PencilStroke(window: window, view: canvas, recognizers: [canvas.drawingGestureRecognizer], asksDelegates: true)
            pencil.down(at: canvas.convert(path[0], to: nil))
            for point in path.dropFirst() { pencil.move(to: canvas.convert(point, to: nil), steps: 12) }
            pencil.lift()
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            // On a slow machine PencilKit changes the strokes later than that.
            let deadline = Date().addingTimeInterval(5)
            while Self.shape(of: canvas.drawing) == before, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        }
    }
}
#endif
