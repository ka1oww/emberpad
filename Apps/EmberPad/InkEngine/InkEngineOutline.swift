import CoreGraphics
import PencilKit

/// A pen stroke as one filled outline (EP227), for a PDF: the area its nib sweeps, sharp at any zoom.
///
/// The nib is an ellipse (a circle for a round pen), and between two samples it sweeps the smallest convex shape round
/// both of them. The outline runs along the right-hand sides of those shapes, round the nib at the end, back along the
/// left-hand sides and round the nib at the start, turning about each sample's nib where the sides change direction. That
/// is the sum of the shapes' borders less the nibs two shapes share, so filled by the nonzero rule it covers exactly
/// what the nib swept, with no seam and nothing blended twice, however the stroke crosses itself.
enum InkEngineOutline {
    /// `stroke`'s outline in page points, before its mask. Empty when it draws nothing.
    static func path(_ stroke: PKStroke) -> CGPath {
        let aspect = InkEngineInkKind(stroke.ink.inkType) == .fountain ? CGFloat(InkEngineNib.fountainAspect) : 1
        return path(thinned(InkEngineStroke.samples(stroke)).map { sample, straight in
            Nib(sample, aspect: aspect, transform: stroke.transform, straight: straight)
        })
    }

    /// `samples` without the ones the outline does not need, as `InkEngineStroke.simplified` drops them, and whether the
    /// stroke runs straight to each from the one before. A straight run ends where the stroke starts to bend, so a shape's
    /// side stays straight right up to its rounded corner.
    private static func thinned(_ samples: [InkEngineSample]) -> [(InkEngineSample, straight: Bool)] {
        guard let first = samples.first else { return [] }
        let look = 4, longest = 24
        func straight(_ from: Int, _ to: Int) -> Bool { to < samples.count && InkEngineStroke.fits(samples, from, to, 0.003) }
        var kept = [(first, straight: false)], start = 0
        while start < samples.count - 1 {
            var end = start + 1
            let runs = straight(start, start + look)
            if runs {
                end = start + look
                while end - start < longest, straight(start, end + 1) { end += 1 }
            } else {
                while end + 1 < samples.count, end - start < longest, !straight(end, end + look),
                      InkEngineStroke.fits(samples, start, end + 1, InkEngineTuning.tolerance) { end += 1 }
            }
            kept.append((samples[end], straight: runs))
            start = end
        }
        return kept
    }

    /// The nib at one sample, in page points: an ellipse `long` by `short` (half axes) whose long axis lies along `axis`.
    struct Nib {
        var center: CGPoint
        var long: CGFloat
        var short: CGFloat
        var axis: CGFloat
        /// The stroke runs straight here from the nib before.
        var straight: Bool

        init(_ sample: InkEngineSample, aspect: CGFloat, transform t: CGAffineTransform, straight: Bool = false) {
            self.straight = straight
            center = sample.location.applying(t)
            long = CGFloat(InkEngineNib.radius(size: sample.size)) * sqrt(abs(t.a * t.d - t.b * t.c))
            short = long * aspect
            let x = cos(sample.azimuth), y = sin(sample.azimuth)
            axis = atan2(t.b * x + t.d * y, t.a * x + t.c * y)
        }

        /// How far the nib reaches from its centre in the direction `angle`.
        func reach(_ angle: CGFloat) -> CGFloat {
            hypot(long * cos(angle - axis), short * sin(angle - axis))
        }

        /// The ellipse's own angle at the point whose outward direction is `angle`, within a quarter turn of it.
        func parameter(_ angle: CGFloat) -> CGFloat {
            let turned = angle - axis
            return turned + InkEngineOutline.wrapped(atan2(short * sin(turned), long * cos(turned)) - turned)
        }

        func point(_ parameter: CGFloat) -> CGPoint {
            let x = long * cos(parameter), y = short * sin(parameter)
            return CGPoint(x: center.x + x * cos(axis) - y * sin(axis), y: center.y + x * sin(axis) + y * cos(axis))
        }

        /// The direction the ellipse runs in at `parameter`, scaled as a Bézier curve's handle needs it.
        func tangent(_ parameter: CGFloat) -> CGPoint {
            let x = -long * sin(parameter), y = short * cos(parameter)
            return CGPoint(x: x * cos(axis) - y * sin(axis), y: x * sin(axis) + y * cos(axis))
        }
    }

    /// The two straight sides of the shape round two nibs: the direction of travel, and how far to its right and left the
    /// direction each side faces lies. An ellipse can make the two differ.
    private struct Sides {
        var heading: CGFloat
        var right: CGFloat
        var left: CGFloat
        var straight: Bool

        /// Nil when the shape has no two such sides: one nib lies inside the other, or they turn about one spot.
        init?(_ a: Nib, _ b: Nib) {
            let dx = b.center.x - a.center.x, dy = b.center.y - a.center.y, distance = hypot(dx, dy)
            guard distance > 1e-6 else { return nil }
            heading = atan2(dy, dx)
            straight = b.straight
            guard let right = Self.side(a, b, heading, distance, -1), let left = Self.side(a, b, heading, distance, 1) else { return nil }
            self.right = right
            self.left = left
        }

        /// Where both nibs reach equally far, `sign` side of the heading: a line there touches both.
        private static func side(_ a: Nib, _ b: Nib, _ heading: CGFloat, _ distance: CGFloat, _ sign: CGFloat) -> CGFloat? {
            var angle = CGFloat.pi / 2
            for _ in 0..<24 {
                let outward = heading + sign * angle
                let share = (a.reach(outward) - b.reach(outward)) / distance
                guard abs(share) < 1 else { return nil }
                let next = acos(share)
                if abs(next - angle) < 1e-6 { return next }
                angle = next
            }
            return nil
        }
    }

    static func path(_ nibs: [Nib]) -> CGPath {
        let path = CGMutablePath()
        let nibs = nibs.filter { $0.long > 0 }
        guard let first = nibs.first else { return path }
        var run = [first], sides: [Sides] = [], covered = false
        for nib in nibs.dropFirst() {
            if let side = Sides(run[run.count - 1], nib) {
                run.append(nib)
                sides.append(side)
            } else {
                // Pressing or turning on the spot: that shape is added whole, and the outline starts again after it.
                add(run, sides, covered: true, to: path)
                addHull(run[run.count - 1], nib, to: path)
                run = [nib]; sides = []; covered = true
            }
        }
        add(run, sides, covered: covered, to: path)
        return path
    }

    /// Adds the outline of `run`. A single nib that a neighbouring shape already covers needs none.
    private static func add(_ run: [Nib], _ sides: [Sides], covered: Bool, to path: CGMutablePath) {
        guard let start = run.first, let end = run.last else { return }
        guard let first = sides.first, let last = sides.last else {
            if !covered {
                path.move(to: rounded(start.point(start.parameter(0))))
                addArc(start, from: 0, by: 2 * .pi, to: path)
                path.closeSubpath()
            }
            return
        }
        path.move(to: rounded(start.point(start.parameter(first.heading - first.right))))
        var facing = first.heading - first.right
        for i in sides.indices {
            let side = sides[i], next = i + 1 < sides.count ? sides[i + 1] : nil
            let turn = next.map { wrapped($0.heading - side.heading) + side.right - $0.right }
            addSide(to: run[i + 1], facing: side.heading - side.right, straight: side.straight, thenTurning: turn,
                    straightAfter: next?.straight ?? false, from: &facing, to: path)
        }
        addArc(end, from: last.heading - last.right, by: last.right + last.left, to: path)
        facing = last.heading + last.left
        for i in sides.indices.reversed() {
            let side = sides[i], next = i > 0 ? sides[i - 1] : nil
            let turn = next.map { wrapped($0.heading - side.heading) + $0.left - side.left }
            addSide(to: run[i], facing: side.heading + side.left, straight: side.straight, thenTurning: turn,
                    straightAfter: next?.straight ?? false, from: &facing, to: path)
        }
        addArc(start, from: first.heading + first.left, by: 2 * .pi - first.left - first.right, to: path)
        path.closeSubpath()
    }

    /// Carries the outline along one side, which faces `side`, to `nib`, and round it by `turn` to the next side (nil at an
    /// end of the stroke). `facing` is the outward direction the outline has reached.
    ///
    /// A slight turn is the stroke's own curve, cut into straight pieces: the outline passes through it as one smooth curve,
    /// so it shows no corners however far a reader zooms in. Where a straight run meets a curve, only the curve bends. A
    /// sharp turn, or one between two straight runs, goes round the nib.
    private static func addSide(to nib: Nib, facing side: CGFloat, straight: Bool, thenTurning turn: CGFloat?, straightAfter: Bool,
                                from facing: inout CGFloat, to path: CGMutablePath) {
        guard let turn, abs(turn) > smoothTurn || straight && straightAfter else {
            let arriving = side + (turn ?? 0) * (straight ? 0 : straightAfter ? 1 : 0.5)
            addCurve(to: nib.point(nib.parameter(arriving)), leaving: facing, arriving: arriving, to: path)
            facing = arriving
            return
        }
        addCurve(to: nib.point(nib.parameter(side)), leaving: facing, arriving: side, to: path)
        addArc(nib, from: side, by: turn, to: path)
        facing = side + turn
    }

    /// The most a curve turns between two of its samples; a corner turns more.
    private static let smoothTurn: CGFloat = 0.7

    /// A curve from where the outline is to `end`, square to the outward directions it leaves and arrives with; a straight
    /// line where that is all it takes, or where the outline doubles back inside the ink.
    private static func addCurve(to end: CGPoint, leaving: CGFloat, arriving: CGFloat, to path: CGMutablePath) {
        let start = path.currentPoint, dx = end.x - start.x, dy = end.y - start.y, length = hypot(dx, dy)
        let out = CGPoint(x: -sin(leaving), y: cos(leaving)), into = CGPoint(x: -sin(arriving), y: cos(arriving))
        // How far the two ends of the curve bow away from the straight line, and whether both run its way.
        let bow = max(abs(out.x * dy - out.y * dx), abs(into.x * dy - into.y * dx)) / 4
        guard bow > 0.004, out.x * dx + out.y * dy > 0.5 * length, into.x * dx + into.y * dy > 0.5 * length else {
            path.addLine(to: rounded(end))
            return
        }
        path.addCurve(to: rounded(end), control1: rounded(CGPoint(x: start.x + out.x * length / 3, y: start.y + out.y * length / 3)),
                      control2: rounded(CGPoint(x: end.x - into.x * length / 3, y: end.y - into.y * length / 3)))
    }

    /// Carries the outline round `nib` from the outward direction `from`, turning by `turn` (the outline is already there).
    private static func addArc(_ nib: Nib, from: CGFloat, by turn: CGFloat, to path: CGMutablePath) {
        let start = nib.parameter(from), sweep = nib.parameter(from + turn) - start
        // Too slight to see as a curve: the next side starts from there.
        if nib.long * (1 - cos(min(abs(sweep), .pi) / 2)) < 0.004 {
            let end = nib.point(start + sweep), now = path.currentPoint
            if hypot(end.x - now.x, end.y - now.y) > 0.01 { path.addLine(to: rounded(end)) }
            return
        }
        let parts = Int((abs(sweep) / (.pi / 2)).rounded(.up)), part = sweep / CGFloat(parts), handle = 4 / 3 * tan(part / 4)
        for i in 0..<parts {
            let a = start + part * CGFloat(i), b = a + part
            let from = nib.point(a), to = nib.point(b), leaving = nib.tangent(a), arriving = nib.tangent(b)
            path.addCurve(to: rounded(to), control1: rounded(CGPoint(x: from.x + leaving.x * handle, y: from.y + leaving.y * handle)),
                          control2: rounded(CGPoint(x: to.x - arriving.x * handle, y: to.y - arriving.y * handle)))
        }
    }

    /// The smallest convex shape round two nibs, whatever their sizes and directions, wound as the outline is.
    private static func addHull(_ a: Nib, _ b: Nib, to path: CGMutablePath) {
        let steps = 48
        path.addLines(between: (0..<steps).map { step in
            let angle = CGFloat(step) / CGFloat(steps) * 2 * .pi, x = cos(angle), y = sin(angle)
            let farther = a.center.x * x + a.center.y * y + a.reach(angle) > b.center.x * x + b.center.y * y + b.reach(angle) ? a : b
            return rounded(farther.point(farther.parameter(angle)))
        })
        path.closeSubpath()
    }

    /// To a hundredth of a point, which is all a PDF needs and keeps it small.
    private static func rounded(_ p: CGPoint) -> CGPoint {
        CGPoint(x: (p.x * 100).rounded() / 100, y: (p.y * 100).rounded() / 100)
    }

    fileprivate static func wrapped(_ angle: CGFloat) -> CGFloat { angle - 2 * .pi * (angle / (2 * .pi)).rounded() }
}
