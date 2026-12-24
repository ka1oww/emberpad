import CoreGraphics
import Foundation
import PencilKit
import simd
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

// EmberPad's own Metal ink engine (EP222 report, sections 4 and 7). EP223 built it as a Debug-only spike of the writing
// surface: the canvas, the Device checks screen and the stress test beside this file, still Debug-only. EP227, stage 1,
// draws finished ink with it in Release builds, only while "New ink (beta)" is on (`NewInkSetting`): PDF export
// (`InkEngineExport`), and since EP228 the class view (`InkEnginePicture`). It only ever reads a drawing: PencilKit stays
// the writing surface and the file format.
//
// The model. A stroke is read from a `PKStroke` (the file format stays PencilKit's) and cut into pieces: a straight
// segment swept by the stroke's nib, with a radius at each end. The renderer draws each piece as a small quad whose
// fragment shader works out the exact distance to it (after Inigo Quilez's MIT-licensed `sdUnevenCapsule`).

/// How a stroke's nib is drawn. The raw values are the shader's.
enum InkEngineInkKind: UInt32, Sendable {
    /// A round nib: PencilKit's pen and monoline inks, and EmberPad's shapes.
    case round = 0
    /// PencilKit's fountain pen: an elliptical nib whose long axis follows each point's azimuth.
    case fountain = 1
    /// PencilKit's marker, EmberPad's highlighter: a chisel nib, see-through, never darker where the
    /// stroke crosses itself.
    case highlighter = 2
    /// The eraser's outline, drawn by the engine (not ink).
    case ring = 3

    init(_ type: PKInk.InkType) {
        switch type {
        case .fountainPen: self = .fountain
        case .marker: self = .highlighter
        default: self = .round
        }
    }

    /// Whether the engine draws `stroke` as PencilKit does. It knows the inks EmberPad writes (the fountain pen, the
    /// highlighter, and the plain pen of shapes and older pages, which is also how the live pen's monoline is saved),
    /// moved, resized or turned. Anything else (a pencil or watercolour pasted in, the fountain pen of before iOS 17.5,
    /// which has a grain, a stretched or mirrored stroke) is PencilKit's to draw.
    static func draws(_ stroke: PKStroke) -> Bool {
        let version = stroke.ink.requiredContentVersion
        switch stroke.ink.inkType {
        case .fountainPen: guard version == .version3 else { return false }
        case .marker, .pen: guard version == .version1 else { return false }
        case .monoline: guard version == .version2 else { return false }
        default: return false
        }
        let t = stroke.transform
        let size = hypot(t.a, t.b), slack = 0.001 * size
        return size > 0 && size.isFinite && abs(t.a - t.d) <= slack && abs(t.b + t.c) <= slack && !losesDot(stroke)
    }

    /// Dots PencilKit itself leaves out, or cuts: a fountain pen's single point once it is moved, resized or turned (it is
    /// clipped to where it was written), and any other stroke whose points all lie on one spot. The page stays as it looks.
    private static func losesDot(_ stroke: PKStroke) -> Bool {
        let path = stroke.path
        guard path.count > 1 else { return stroke.ink.inkType == .fountainPen && !stroke.transform.isIdentity }
        guard stroke.ink.inkType != .fountainPen, let first = path.first?.location else { return false }
        return path.allSatisfy { $0.location == first }
    }
}

/// The nib, fitted against PencilKit's own render (EP223). PencilKit draws every ink `2 × (size − 2)` points across
/// at its widest and nothing below a size of 2 (pen-feel scout E1b, re-measured for EP223).
enum InkEngineNib {
    /// Half the widest line a point of `size` draws.
    static func radius(size: CGFloat) -> Float { Float(max(size - 2, 0)) }

    /// The fountain pen's nib: its short axis over its long one. PencilKit's fountain pen draws a line a quarter as
    /// wide along its azimuth as across it (0.54 against 2.00 at size 3, 1.46 at 45 degrees: an ellipse).
    static let fountainAspect: Float = 0.25
    /// The marker's nib: a stadium `markerLength` × the point size's height long (along the azimuth) and
    /// `markerThickness` × its width thick. Fitted to PencilKit's render for EP223 at EmberPad's three highlighter widths,
    /// the nib across the stroke.
    nonisolated(unsafe) static var markerLength: Float = 1.43
    nonisolated(unsafe) static var markerThickness: Float = 0.65
    /// How much ink the marker lays down while it travels its own thickness, for a point size of 0, and how much more
    /// for each point of size. The ink's opacity there is `1 - exp(-ink)` of its alpha: 0.66 at size 5.
    nonisolated(unsafe) static var markerInk: Float = 1.0
    nonisolated(unsafe) static var markerInkPerSize: Float = 0.035

    /// The direction of the nib's long axis for a point's `azimuth`, in the stroke's own space (y down).
    static func axis(azimuth: CGFloat) -> SIMD2<Float> { SIMD2(Float(cos(azimuth)), Float(sin(azimuth))) }
}

/// The engine's cost-against-look settings, kept as settings so the Device checks screen can try them on the iPad.
enum InkEngineTuning {
    /// The spacing, in page points, at which a `PKStroke`'s curve is sampled into pieces. Fine enough that the tightest
    /// turn of a thick pen stays round at 8x zoom; `tolerance` then drops the samples a straight run does not need.
    nonisolated(unsafe) static var spacing: CGFloat = 0.5
    /// How far, in page points, a piece may stand off the samples it replaces, in place and in nib radius: where a
    /// stroke runs straight one long piece draws what several short ones would. A fifth of a pixel at 4x zoom.
    nonisolated(unsafe) static var tolerance: CGFloat = 0.025
    /// How far apart, in page points, the tips of two neighbouring pieces' nibs may stand where the nib turns.
    static let tipGap: Float = 0.1
    /// How many neighbouring pieces either side a pixel is shared with.
    nonisolated(unsafe) static var penWindow: UInt32 = 1

    /// How many pixels an edge fades over.
    nonisolated(unsafe) static var edgePixels: Float = 1.3
}

/// One piece of a stroke as the GPU reads it. The layout is the shader's `Piece`.
struct InkEnginePiece: Equatable {
    var a: SIMD2<Float>
    var b: SIMD2<Float>
    /// The nib's long semi-axis at `a` and at `b`, in page points. (A marker's piece holds its chisel nib here and in
    /// `aspect` instead: see `markerPieces`.)
    var ra: Float
    var rb: Float
    /// The nib's long axis (a unit vector), and its short axis over its long one (1 for a round nib).
    var axis: SIMD2<Float>
    var aspect: Float
    /// The stroke's index in the stroke table.
    var stroke: UInt32
}

/// One stroke's entry in the stroke table. The layout is the shader's `StrokeInfo`.
struct InkEngineStrokeInfo: Equatable {
    /// Premultiplied.
    var color: SIMD4<Float>
    var firstPiece: UInt32
    var pieceCount: UInt32
    var cutStart: UInt32
    var cutCount: UInt32
    /// How many pieces either side a pixel is shared with: the nearest of them draws it, so the stroke is blended
    /// once where its pieces overlap.
    var window: UInt32
    var kind: UInt32
    var pad: SIMD2<UInt32> = .zero
}

/// A cut the partial eraser made: a capsule in page points. Ink inside it is not drawn. The layout is the shader's.
struct InkEngineCut: Equatable {
    var a: SIMD2<Float>
    var b: SIMD2<Float>
    var radius: Float
    var pad: Float = 0
}

/// What a stroke is clipped to: the mask PencilKit's partial eraser leaves on the ink it cuts, and the outline a filled
/// shape's disc shows through (`ShapeInk.fillStroke`). PencilKit keeps it in the stroke's own space; here it is in page
/// points, where the stroke lies.
struct InkEngineMask {
    var path: CGPath
    var evenOdd: Bool
}

/// A stroke in the engine's own form: its pieces, colour, nib kind and bounds, and the eraser's cuts.
struct InkEngineStroke {
    var kind: InkEngineInkKind
    /// Straight, not premultiplied.
    var color: SIMD4<Float>
    var pieces: [InkEnginePiece]
    var bounds: CGRect
    var cuts: [InkEngineCut] = []
    private(set) var mask: InkEngineMask?
    /// The sharing window asked for, nil for the engine's own (`InkEngineTuning.penWindow`).
    private var sharing: UInt32?

    init(kind: InkEngineInkKind, color: SIMD4<Float>, pieces: [InkEnginePiece]) {
        self.kind = kind
        self.color = color
        self.pieces = pieces
        bounds = Self.bounds(of: pieces)
    }

    /// The stroke PencilKit would draw for `stroke`: its curve (PencilKit's uniform cubic B-spline) sampled every
    /// `spacing` points with its sizes and azimuths, through its transform, and clipped to its mask.
    init(_ stroke: PKStroke, window: UInt32? = nil) {
        let kind = InkEngineInkKind(stroke.ink.inkType)
        self.init(kind: kind, color: InkEngineColor.rgba(stroke.ink.color),
                  pieces: Self.pieces(Self.simplified(Self.samples(stroke), tolerance: InkEngineTuning.tolerance), kind: kind,
                                      transform: stroke.transform))
        sharing = window
        mask = Self.mask(stroke)
        if let mask { bounds = bounds.intersection(mask.path.boundingBoxOfPath) }
    }

    /// Points along `stroke`'s curve, close enough together that a tight turn of a thick pen stays round.
    static func samples(_ stroke: PKStroke) -> [InkEngineSample] {
        let path = stroke.path
        let samples = turnsPastHalfCircle(path) ? turningTheShortWay(path)
            : path.interpolatedPoints(by: .distance(InkEngineTuning.spacing)).map { InkEngineSample($0) }
        // A dot's path can be too short to give a point.
        return samples.isEmpty ? path.map { InkEngineSample($0) } : samples
    }

    /// Whether the azimuth steps over the half circle, where it jumps from pi to minus pi, between two of `path`'s points.
    private static func turnsPastHalfCircle(_ path: PKStrokePath) -> Bool {
        zip(path, path.dropFirst()).contains { abs($1.azimuth - $0.azimuth) > .pi }
    }

    /// The samples of a path that does. `interpolatedPoints` gives such a step azimuths from all the way round the other
    /// side, so the nib would spin on the spot and pinch the line; PencilKit draws it turning the short way.
    private static func turningTheShortWay(_ path: PKStrokePath) -> [InkEngineSample] {
        var samples: [InkEngineSample] = [], at: CGFloat = 0
        let last = CGFloat(path.count - 1)
        while true {
            var sample = InkEngineSample(path.interpolatedPoint(at: at))
            let from = min(Int(at), path.count - 2), start = path[from].azimuth, turn = path[from + 1].azimuth - start
            if abs(turn) > .pi { sample.azimuth = start + (turn - 2 * .pi * (turn / (2 * .pi)).rounded()) * (at - CGFloat(from)) }
            samples.append(sample)
            let next = path.parametricValue(at, offsetBy: .distance(InkEngineTuning.spacing))
            guard at < last, next > at else { return samples }
            at = min(next, last)
        }
    }

    static func mask(_ stroke: PKStroke) -> InkEngineMask? {
        guard let mask = stroke.mask else { return nil }
        var transform = stroke.transform
        #if canImport(UIKit)
        let evenOdd = mask.usesEvenOddFillRule
        #else
        let evenOdd = mask.windingRule == .evenOdd
        #endif
        return InkEngineMask(path: mask.cgPath.copy(using: &transform) ?? mask.cgPath, evenOdd: evenOdd)
    }

    /// `samples` without the ones a straight, evenly widening piece between their neighbours already passes through,
    /// within `tolerance` page points, and while the nib hardly turns.
    static func simplified(_ samples: [InkEngineSample], tolerance: CGFloat, longest: Int = 24) -> [InkEngineSample] {
        guard samples.count > 2, tolerance > 0 else { return samples }
        var kept = [samples[0]]
        var start = 0
        while start < samples.count - 1 {
            var end = start + 1
            while end + 1 < samples.count, end + 1 - start <= longest, fits(samples, start, end + 1, tolerance) { end += 1 }
            kept.append(samples[end])
            start = end
        }
        return kept
    }

    /// Whether one straight piece from sample `from` to sample `to` passes through those between them.
    static func fits(_ samples: [InkEngineSample], _ from: Int, _ to: Int, _ tolerance: CGFloat) -> Bool {
        let a = samples[from], b = samples[to]
        // The nib may turn about 8 degrees over a piece.
        guard abs(cos(a.azimuth - b.azimuth)) > 0.99 else { return false }
        let dx = b.location.x - a.location.x, dy = b.location.y - a.location.y
        let length = hypot(dx, dy)
        guard length > 1e-6 else { return false }
        for i in (from + 1)..<to {
            let s = samples[i]
            let x = s.location.x - a.location.x, y = s.location.y - a.location.y
            let along = (x * dx + y * dy) / (length * length)
            guard along >= 0, along <= 1, abs(x * dy - y * dx) / length <= tolerance,
                  abs(a.size + (b.size - a.size) * along - s.size) <= tolerance else { return false }
        }
        return true
    }

    /// The eraser's outline: a grey ring of `radius` page points about `center`, a pixel and a half wide.
    init(ring center: CGPoint, radius: CGFloat) {
        let c = SIMD2(Float(center.x), Float(center.y))
        self.init(kind: .ring, color: SIMD4(0.45, 0.45, 0.48, 0.9),
                  pieces: [InkEnginePiece(a: c, b: c, ra: Float(radius), rb: Float(radius), axis: SIMD2(1, 0), aspect: 1,
                                          stroke: 0)])
    }

    /// The pieces through `samples` (page points, before `transform`).
    static func pieces(_ samples: [InkEngineSample], kind: InkEngineInkKind, transform: CGAffineTransform = .identity)
        -> [InkEnginePiece] {
        guard let first = samples.first else { return [] }
        if kind == .highlighter { return markerPieces(samples, transform: transform) }
        let linear = CGAffineTransform(a: transform.a, b: transform.b, c: transform.c, d: transform.d, tx: 0, ty: 0)
        let scale = Float(sqrt(abs(transform.a * transform.d - transform.b * transform.c)))
        let aspect: Float = switch kind {
        case .fountain: InkEngineNib.fountainAspect
        case .highlighter, .round, .ring: 1
        }
        func placed(_ s: InkEngineSample) -> (SIMD2<Float>, Float, SIMD2<Float>) {
            let p = s.location.applying(transform)
            let axis = CGPoint(x: cos(s.azimuth), y: sin(s.azimuth)).applying(linear)
            let length = max(hypot(axis.x, axis.y), 1e-6)
            return (SIMD2(Float(p.x), Float(p.y)), InkEngineNib.radius(size: s.size) * scale,
                    SIMD2(Float(axis.x / length), Float(axis.y / length)))
        }
        let placedSamples = samples.map(placed)
        if placedSamples.count == 1 {
            let (p, r, axis) = placed(first)
            return [InkEnginePiece(a: p, b: p, ra: r, rb: r, axis: axis, aspect: aspect, stroke: 0)]
        }
        var pieces: [InkEnginePiece] = []
        pieces.reserveCapacity(placedSamples.count - 1)
        for i in 1..<placedSamples.count {
            let (a, ra, axisA) = placedSamples[i - 1]
            let (b, rb, signedB) = placedSamples[i]
            // An axis has no sign, so the two ends are first made to agree.
            let axisB = simd_dot(axisA, signedB) < 0 ? -signedB : signedB
            // A piece's nib keeps one direction, so where the nib turns, the thin tips of two pieces' nibs stand apart and
            // leave a nick in the outside of a tight curve. There the piece is cut into as many as keep the tips together.
            let turn = aspect < 1 ? acos(min(max(simd_dot(axisA, axisB), -1), 1)) : 0
            let parts = max(1, Int((turn * max(ra, rb) / InkEngineTuning.tipGap).rounded(.up)))
            for part in 0..<parts {
                let from = Float(part) / Float(parts), to = Float(part + 1) / Float(parts)
                let axis = axisA + (axisB - axisA) * (from + to) / 2
                pieces.append(InkEnginePiece(a: a + (b - a) * from, b: a + (b - a) * to, ra: ra + (rb - ra) * from,
                                             rb: ra + (rb - ra) * to, axis: simd_normalize(axis), aspect: aspect, stroke: 0))
            }
        }
        return pieces
    }

    /// A marker stroke's pieces: `ra` and `rb` are its nib's half length and half thickness, `aspect` the ink it lays
    /// down for each page point it travels.
    private static func markerPieces(_ samples: [InkEngineSample], transform: CGAffineTransform) -> [InkEnginePiece] {
        let linear = CGAffineTransform(a: transform.a, b: transform.b, c: transform.c, d: transform.d, tx: 0, ty: 0)
        let scale = Float(sqrt(abs(transform.a * transform.d - transform.b * transform.c)))
        // A tap is a path too short to lay ink down: it is given half a point.
        let path = samples.count > 1 ? samples : [samples[0], {
            var end = samples[0]
            end.location.x += 0.5
            return end
        }()]
        return zip(path, path.dropFirst()).map { from, to in
            let a = from.location.applying(transform), b = to.location.applying(transform)
            let one = InkEngineNib.axis(azimuth: from.azimuth), two = InkEngineNib.axis(azimuth: to.azimuth)
            let mean = simd_dot(one, two) < 0 ? one - two : one + two
            let turned = CGPoint(x: CGFloat(mean.x), y: CGFloat(mean.y)).applying(linear)
            let axis = simd_normalize(SIMD2(Float(turned.x), Float(turned.y)))
            let width = Float(from.size + to.size) / 2, height = Float(from.height + to.height) / 2
            let thickness = InkEngineNib.markerThickness * width
            let flow = (InkEngineNib.markerInk + InkEngineNib.markerInkPerSize * width) / thickness
            return InkEnginePiece(a: SIMD2(Float(a.x), Float(a.y)), b: SIMD2(Float(b.x), Float(b.y)),
                                  ra: InkEngineNib.markerLength * height * scale / 2, rb: thickness * scale / 2, axis: axis,
                                  aspect: flow / scale, stroke: 0)
        }
    }

    static func bounds(of pieces: [InkEnginePiece]) -> CGRect {
        guard let first = pieces.first else { return .null }
        var lo = simd_min(first.a, first.b), hi = simd_max(first.a, first.b), r = max(first.ra, first.rb)
        for p in pieces.dropFirst() {
            lo = simd_min(lo, simd_min(p.a, p.b))
            hi = simd_max(hi, simd_max(p.a, p.b))
            r = max(r, max(p.ra, p.rb))
        }
        return CGRect(x: CGFloat(lo.x - r), y: CGFloat(lo.y - r), width: CGFloat(hi.x - lo.x + 2 * r),
                      height: CGFloat(hi.y - lo.y + 2 * r))
    }

    /// The window of neighbouring pieces a pixel is shared with (see `InkEngineStrokeInfo.window`).
    var window: UInt32 {
        guard kind != .ring, kind != .highlighter, pieces.count > 1 else { return 0 }
        return sharing ?? InkEngineTuning.penWindow
    }

    /// Whether the eraser's capsule from `a` to `b` of `radius` touches ink of this stroke that one earlier cut has not
    /// already taken whole (rubbing over a bare patch cuts nothing more).
    func touches(_ a: SIMD2<Float>, _ b: SIMD2<Float>, radius: Float) -> Bool {
        let box = CGRect(x: CGFloat(min(a.x, b.x) - radius), y: CGFloat(min(a.y, b.y) - radius),
                         width: CGFloat(abs(a.x - b.x) + 2 * radius), height: CGFloat(abs(a.y - b.y) + 2 * radius))
        guard box.intersects(bounds) else { return false }
        return pieces.contains { piece in
            let nib = max(piece.ra, piece.rb)
            guard InkEngineGeometry.segmentDistance(a, b, piece.a, piece.b) <= radius + nib else { return false }
            return !cuts.contains { cut in
                InkEngineGeometry.pointDistance(piece.a, cut.a, cut.b) <= cut.radius - nib
                    && InkEngineGeometry.pointDistance(piece.b, cut.a, cut.b) <= cut.radius - nib
            }
        }
    }

    /// Cuts the capsule out. A sweep that carries straight on from the stroke's last cut makes that cut longer instead
    /// of adding one (`joining`: the last cut is this sweep's own), so a long straight sweep stays a few cuts.
    mutating func cut(_ new: InkEngineCut, joining: Bool) {
        if joining, let last = cuts.last, last.radius == new.radius, last.b == new.a, last.a != last.b,
           InkEngineGeometry.pointDistance(last.b, last.a, new.b) < 0.05, simd_dot(last.b - last.a, new.b - new.a) > 0 {
            cuts[cuts.count - 1].b = new.b
        } else {
            cuts.append(new)
        }
    }
}

/// One point along a stroke: where it is, and the size and azimuth PencilKit draws it with.
struct InkEngineSample: Equatable {
    var location: CGPoint
    /// The point size's width. The marker's nib also has a height; every other ink is drawn by the width alone.
    var size: CGFloat
    var height: CGFloat
    var azimuth: CGFloat

    init(location: CGPoint, size: CGFloat, height: CGFloat? = nil, azimuth: CGFloat) {
        self.location = location; self.size = size; self.height = height ?? size; self.azimuth = azimuth
    }

    init(_ point: PKStrokePoint) {
        self.init(location: point.location, size: point.size.width, height: point.size.height, azimuth: point.azimuth)
    }
}

enum InkEngineColor {
    /// `color` as straight RGBA in sRGB.
    static func rgba(_ color: CGColor) -> SIMD4<Float> {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let converted = color.converted(to: srgb, intent: .defaultIntent, options: nil) ?? color
        let c = converted.components ?? [0, 0, 0, 1]
        switch c.count {
        case 2: return SIMD4(Float(c[0]), Float(c[0]), Float(c[0]), Float(c[1]))
        case 4...: return SIMD4(Float(c[0]), Float(c[1]), Float(c[2]), Float(c[3]))
        default: return SIMD4(0, 0, 0, 1)
        }
    }

    #if canImport(UIKit)
    static func rgba(_ color: UIColor) -> SIMD4<Float> {
        rgba(color.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light)).cgColor)
    }
    #else
    static func rgba(_ color: NSColor) -> SIMD4<Float> { rgba(color.cgColor) }
    #endif

    static func premultiplied(_ c: SIMD4<Float>) -> SIMD4<Float> { SIMD4(c.x * c.w, c.y * c.w, c.z * c.w, c.w) }
}

enum InkEngineGeometry {
    /// The shortest distance between segments `p0 p1` and `q0 q1`.
    static func segmentDistance(_ p0: SIMD2<Float>, _ p1: SIMD2<Float>, _ q0: SIMD2<Float>, _ q1: SIMD2<Float>) -> Float {
        if segmentsCross(p0, p1, q0, q1) { return 0 }
        return min(min(pointDistance(p0, q0, q1), pointDistance(p1, q0, q1)),
                   min(pointDistance(q0, p0, p1), pointDistance(q1, p0, p1)))
    }

    static func pointDistance(_ p: SIMD2<Float>, _ a: SIMD2<Float>, _ b: SIMD2<Float>) -> Float {
        let ab = b - a
        let lengthSquared = simd_length_squared(ab)
        let t = lengthSquared > 0 ? min(max(simd_dot(p - a, ab) / lengthSquared, 0), 1) : 0
        return simd_distance(p, a + t * ab)
    }

    private static func segmentsCross(_ p0: SIMD2<Float>, _ p1: SIMD2<Float>, _ q0: SIMD2<Float>, _ q1: SIMD2<Float>) -> Bool {
        func cross(_ u: SIMD2<Float>, _ v: SIMD2<Float>) -> Float { u.x * v.y - u.y * v.x }
        let d1 = cross(q1 - q0, p0 - q0), d2 = cross(q1 - q0, p1 - q0)
        let d3 = cross(p1 - p0, q0 - p0), d4 = cross(p1 - p0, q1 - p0)
        return ((d1 > 0 && d2 < 0) || (d1 < 0 && d2 > 0)) && ((d3 > 0 && d4 < 0) || (d3 < 0 && d4 > 0))
    }
}

/// A page of strokes in the engine's form, with a uniform grid of 64 pt cells listing the strokes that cross each, so
/// a frame finds what the screen shows, and an erase what it touches, without looking at every stroke.
struct InkEnginePage {
    static let cell: CGFloat = 64

    let size: CGSize
    private(set) var strokes: [InkEngineStroke] = []
    /// Bumped by every change, so the renderer knows when to send the page to the GPU again.
    private(set) var revision = 0
    /// Bumped when strokes are taken away, so what the renderer holds of the page no longer begins it.
    private(set) var generation = 0
    /// The strokes the eraser has cut, in drawing order.
    private(set) var cutStrokes: [Int] = []
    /// How many cuts each stroke had when the eraser came down.
    private var sweepStart: [Int] = []
    private var grid: [Int: [Int]] = [:]
    private var columns: Int { Int((size.width / Self.cell).rounded(.up)) + 1 }

    init(size: CGSize, strokes: [InkEngineStroke] = []) {
        self.size = size
        for stroke in strokes { append(stroke) }
    }

    init(size: CGSize, drawing: PKDrawing) {
        self.init(size: size, strokes: drawing.strokes.map { InkEngineStroke($0) })
    }

    var pieceCount: Int { strokes.reduce(0) { $0 + $1.pieces.count } }

    mutating func append(_ stroke: InkEngineStroke) {
        let index = strokes.count
        var stroke = stroke
        for i in stroke.pieces.indices { stroke.pieces[i].stroke = UInt32(index) }
        strokes.append(stroke)
        if !stroke.cuts.isEmpty { cutStrokes.append(index) }
        for key in cells(in: stroke.bounds) { grid[key, default: []].append(index) }
        revision += 1
    }

    mutating func removeLast() {
        guard let last = strokes.popLast() else { return }
        let index = strokes.count
        for key in cells(in: last.bounds) { grid[key]?.removeAll { $0 == index } }
        cutStrokes.removeAll { $0 == index }
        revision += 1
        generation += 1
    }

    mutating func removeAll() {
        strokes = []
        grid = [:]
        cutStrokes = []
        revision += 1
        generation += 1
    }

    /// The indices of the strokes whose bounds meet `rect`, in drawing order.
    func strokes(in rect: CGRect) -> [Int] {
        var seen = [Bool](repeating: false, count: strokes.count)
        for key in cells(in: rect) { for index in grid[key] ?? [] { seen[index] = true } }
        return seen.indices.filter { seen[$0] && strokes[$0].bounds.intersects(rect) }
    }

    /// The eraser comes down: returns how many cuts each stroke has, for `restoreCuts` to take this sweep back.
    mutating func beginErase() -> [Int] {
        sweepStart = strokes.map(\.cuts.count)
        return sweepStart
    }

    /// Cuts the eraser's capsule from `a` to `b` (page points) out of every stroke it touches. Returns how many it cut.
    @discardableResult
    mutating func erase(from a: CGPoint, to b: CGPoint, radius: CGFloat) -> Int {
        let fa = SIMD2(Float(a.x), Float(a.y)), fb = SIMD2(Float(b.x), Float(b.y)), r = Float(radius)
        let box = CGRect(x: min(a.x, b.x) - radius, y: min(a.y, b.y) - radius,
                         width: abs(a.x - b.x) + 2 * radius, height: abs(a.y - b.y) + 2 * radius)
        var cut = 0
        for index in strokes(in: box) where strokes[index].touches(fa, fb, radius: r) {
            let joining = index < sweepStart.count && strokes[index].cuts.count > sweepStart[index]
            strokes[index].cut(InkEngineCut(a: fa, b: fb, radius: r), joining: joining)
            cut += 1
        }
        if cut > 0 { cutsChanged() }
        return cut
    }

    /// Takes back every cut made since the strokes had `counts` of them (an undo of one eraser sweep).
    mutating func restoreCuts(_ counts: [Int]) {
        for (index, count) in counts.enumerated() where index < strokes.count && strokes[index].cuts.count > count {
            strokes[index].cuts.removeLast(strokes[index].cuts.count - count)
        }
        sweepStart = []
        cutsChanged()
    }

    private mutating func cutsChanged() {
        cutStrokes = strokes.indices.filter { !strokes[$0].cuts.isEmpty }
        revision += 1
    }

    private func cells(in rect: CGRect) -> [Int] {
        guard !rect.isNull else { return [] }
        let cols = columns
        let maxX = cols - 1, maxY = Int((size.height / Self.cell).rounded(.up))
        func clamp(_ v: CGFloat, _ hi: Int) -> Int { min(max(Int((v / Self.cell).rounded(.down)), 0), hi) }
        let x0 = clamp(rect.minX, maxX), x1 = clamp(rect.maxX, maxX)
        let y0 = clamp(rect.minY, maxY), y1 = clamp(rect.maxY, maxY)
        var keys: [Int] = []
        for y in y0...y1 { for x in x0...x1 { keys.append(y * cols + x) } }
        return keys
    }
}
