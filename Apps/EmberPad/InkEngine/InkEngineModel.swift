#if DEBUG
import CoreGraphics
import Foundation
import PencilKit
import simd
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

// EP223, stage 0 of the Metal ink engine (EP222 report, sections 4 and 7): a Debug-only device spike. Nothing in
// `Apps/EmberPad/InkEngine` is compiled into a Release build, and nothing outside the Device checks screen and the
// device stress test uses it: PencilKit stays the only real writing surface.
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
    /// PencilKit's marker, EmberPad's highlighter: a flatter elliptical nib, see-through, never darker where the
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
}

/// The nib, fitted against PencilKit's own render (EP223). PencilKit draws every ink `2 × (size − 2)` points across
/// at its widest and nothing below a size of 2 (pen-feel scout E1b, re-measured for EP223).
enum InkEngineNib {
    /// Half the widest line a point of `size` draws.
    static func radius(size: CGFloat) -> Float { Float(max(size - 2, 0)) }

    /// The fountain pen's nib: its short axis over its long one. PencilKit's fountain pen draws a line a quarter as
    /// wide along its azimuth as across it (0.54 against 2.00 at size 3, 1.46 at 45 degrees: an ellipse).
    static let fountainAspect: Float = 0.25
    /// The marker's nib, short axis over long.
    nonisolated(unsafe) static var markerAspect: Float = 0.36
    /// The marker's opacity where its nib lies across the stroke (widest), and along it (thinnest), as a share of
    /// the ink's alpha. PencilKit lays about as much ink down whichever way the nib lies, so a wide line is paler.
    static let markerOpacityAcross: Float = 0.74
    static let markerOpacityAlong: Float = 0.98
    /// The marker's radius as a share of the fountain pen's for the same size: its edge is soft.
    nonisolated(unsafe) static var markerRadiusScale: Float = 0.89

    /// The direction of the nib's long axis for a point's `azimuth`, in the stroke's own space (y down).
    static func axis(azimuth: CGFloat) -> SIMD2<Float> { SIMD2(Float(cos(azimuth)), Float(sin(azimuth))) }
}

/// The engine's cost-against-look settings, kept as settings so the Device checks screen can try them on the iPad.
enum InkEngineTuning {
    /// The spacing, in page points, at which a `PKStroke`'s curve is sampled into pieces, as a share of its nib's
    /// radius, and its least and most. Fine enough that a tight letter stays round at 8x zoom.
    nonisolated(unsafe) static var spacingPerRadius: CGFloat = 1
    nonisolated(unsafe) static var minimumSpacing: CGFloat = 1
    nonisolated(unsafe) static var maximumSpacing: CGFloat = 3
    /// How many neighbouring pieces either side a pixel is shared with, for the pen and for the highlighter.
    nonisolated(unsafe) static var penWindow: UInt32 = 1
    nonisolated(unsafe) static var highlighterWindow: UInt32 = 3

    static func spacing(radius: CGFloat) -> CGFloat {
        min(max(radius * spacingPerRadius, minimumSpacing), maximumSpacing)
    }

    static func window(kind: InkEngineInkKind) -> UInt32 { kind == .highlighter ? highlighterWindow : penWindow }
}

/// One piece of a stroke as the GPU reads it. The layout is the shader's `Piece`.
struct InkEnginePiece: Equatable {
    var a: SIMD2<Float>
    var b: SIMD2<Float>
    /// The nib's long semi-axis at `a` and at `b`, in page points.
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

/// A stroke in the engine's own form: its pieces, colour, nib kind and bounds, and the eraser's cuts.
struct InkEngineStroke {
    var kind: InkEngineInkKind
    /// Straight, not premultiplied.
    var color: SIMD4<Float>
    var pieces: [InkEnginePiece]
    var bounds: CGRect
    var cuts: [InkEngineCut] = []

    init(kind: InkEngineInkKind, color: SIMD4<Float>, pieces: [InkEnginePiece]) {
        self.kind = kind
        self.color = color
        self.pieces = pieces
        bounds = Self.bounds(of: pieces)
    }

    /// The stroke PencilKit would draw for `stroke`: its curve (PencilKit's uniform cubic B-spline) sampled every
    /// `spacing` points with its sizes and azimuths, through its transform. A mask (PencilKit's own partial erase) is
    /// not read in stage 0.
    init(_ stroke: PKStroke) {
        let kind = InkEngineInkKind(stroke.ink.inkType)
        let widest = stroke.path.reduce(CGFloat(0)) { max($0, $1.size.width) }
        let spacing = InkEngineTuning.spacing(radius: CGFloat(InkEngineNib.radius(size: widest)))
        let samples = Array(stroke.path.interpolatedPoints(by: .distance(spacing)))
        self.init(kind: kind, color: InkEngineColor.rgba(stroke.ink.color),
                  pieces: Self.pieces(samples.map { InkEngineSample($0) }, kind: kind, transform: stroke.transform))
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
        let linear = CGAffineTransform(a: transform.a, b: transform.b, c: transform.c, d: transform.d, tx: 0, ty: 0)
        let scale = Float(sqrt(abs(transform.a * transform.d - transform.b * transform.c)))
        let aspect: Float = switch kind {
        case .fountain: InkEngineNib.fountainAspect
        case .highlighter: InkEngineNib.markerAspect
        case .round, .ring: 1
        }
        let radiusScale: Float = kind == .highlighter ? InkEngineNib.markerRadiusScale : 1
        func placed(_ s: InkEngineSample) -> (SIMD2<Float>, Float, SIMD2<Float>) {
            let p = s.location.applying(transform)
            let axis = CGPoint(x: cos(s.azimuth), y: sin(s.azimuth)).applying(linear)
            let length = max(hypot(axis.x, axis.y), 1e-6)
            return (SIMD2(Float(p.x), Float(p.y)), InkEngineNib.radius(size: s.size) * scale * radiusScale,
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
            let (b, rb, axisB) = placedSamples[i]
            // The nib's axis halfway along: an axis has no sign, so the two ends are first made to agree.
            var axis = simd_dot(axisA, axisB) < 0 ? axisA - axisB : axisA + axisB
            let length = simd_length(axis)
            axis = length > 1e-6 ? axis / length : axisA
            pieces.append(InkEnginePiece(a: a, b: b, ra: ra, rb: rb, axis: axis, aspect: aspect, stroke: 0))
        }
        return pieces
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
        guard kind != .ring, pieces.count > 1 else { return 0 }
        return InkEngineTuning.window(kind: kind)
    }

    /// Whether the eraser's capsule from `a` to `b` of `radius` touches this stroke's ink.
    func touches(_ a: SIMD2<Float>, _ b: SIMD2<Float>, radius: Float) -> Bool {
        let box = CGRect(x: CGFloat(min(a.x, b.x) - radius), y: CGFloat(min(a.y, b.y) - radius),
                         width: CGFloat(abs(a.x - b.x) + 2 * radius), height: CGFloat(abs(a.y - b.y) + 2 * radius))
        guard box.intersects(bounds) else { return false }
        return pieces.contains { piece in
            InkEngineGeometry.segmentDistance(a, b, piece.a, piece.b) <= radius + max(piece.ra, piece.rb)
        }
    }
}

/// One point along a stroke: where it is, and the size and azimuth PencilKit draws it with.
struct InkEngineSample: Equatable {
    var location: CGPoint
    var size: CGFloat
    var azimuth: CGFloat

    init(location: CGPoint, size: CGFloat, azimuth: CGFloat) {
        self.location = location; self.size = size; self.azimuth = azimuth
    }

    init(_ point: PKStrokePoint) {
        self.init(location: point.location, size: point.size.width, azimuth: point.azimuth)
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
        strokes.append(stroke)
        for key in cells(in: stroke.bounds) { grid[key, default: []].append(index) }
        revision += 1
    }

    mutating func removeLast() {
        guard let last = strokes.popLast() else { return }
        let index = strokes.count
        for key in cells(in: last.bounds) { grid[key]?.removeAll { $0 == index } }
        revision += 1
    }

    mutating func removeAll() {
        strokes = []
        grid = [:]
        revision += 1
    }

    /// The indices of the strokes whose bounds meet `rect`, in drawing order.
    func strokes(in rect: CGRect) -> [Int] {
        var seen = Set<Int>()
        for key in cells(in: rect) { for index in grid[key] ?? [] { seen.insert(index) } }
        return seen.filter { strokes[$0].bounds.intersects(rect) }.sorted()
    }

    /// Cuts the eraser's capsule from `a` to `b` (page points) out of every stroke it touches. Returns how many it cut.
    @discardableResult
    mutating func erase(from a: CGPoint, to b: CGPoint, radius: CGFloat) -> Int {
        let fa = SIMD2(Float(a.x), Float(a.y)), fb = SIMD2(Float(b.x), Float(b.y)), r = Float(radius)
        let box = CGRect(x: min(a.x, b.x) - radius, y: min(a.y, b.y) - radius,
                         width: abs(a.x - b.x) + 2 * radius, height: abs(a.y - b.y) + 2 * radius)
        var cut = 0
        for index in strokes(in: box) where strokes[index].touches(fa, fb, radius: r) {
            strokes[index].cuts.append(InkEngineCut(a: fa, b: fb, radius: r))
            cut += 1
        }
        if cut > 0 { revision += 1 }
        return cut
    }

    /// Takes back every cut made since the stroke had `counts[i]` of them (an undo of one eraser sweep).
    mutating func restoreCuts(_ counts: [Int]) {
        for (index, count) in counts.enumerated() where index < strokes.count && strokes[index].cuts.count > count {
            strokes[index].cuts.removeLast(strokes[index].cuts.count - count)
        }
        revision += 1
    }

    var cutCounts: [Int] { strokes.map(\.cuts.count) }

    private func cells(in rect: CGRect) -> [Int] {
        guard !rect.isNull, !rect.isEmpty || rect.width == 0 else { return [] }
        let x0 = max(0, Int((rect.minX / Self.cell).rounded(.down))), x1 = max(x0, Int((rect.maxX / Self.cell).rounded(.down)))
        let y0 = max(0, Int((rect.minY / Self.cell).rounded(.down))), y1 = max(y0, Int((rect.maxY / Self.cell).rounded(.down)))
        let cols = columns
        let maxX = cols - 1, maxY = Int((size.height / Self.cell).rounded(.up))
        var keys: [Int] = []
        for y in y0...min(y1, maxY) { for x in x0...min(x1, maxX) { keys.append(y * cols + x) } }
        return keys
    }
}
#endif
