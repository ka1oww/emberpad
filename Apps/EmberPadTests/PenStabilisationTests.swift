import XCTest
import PencilKit
@testable import EmberPad

/// The pen's optional Stabilisation: it steadies the line's position, the same way while the stroke is written and
/// after the Pencil lifts, and it is off unless the teacher turns it on. Every fixture is synthetic.
@MainActor
final class PenStabilisationTests: XCTestCase {
    private let penWidth = Theme.penWidths[Theme.penDefaultWidthIndex]

    // MARK: Off by default

    func testStabilisationIsOffByDefault() {
        XCTAssertEqual(PenFeelSettings().stabilisation, 0)
        XCTAssertEqual(ToolSettings().penStabilisation, 0)
        XCTAssertEqual(ToolSettings().penFeel.stabilisation, 0)
        XCTAssertEqual(PenFeel.stabilisationLength(level: 0), 0)
    }

    func testOffLeavesEveryPointExactlyWhereThePencilWent() {
        let written = Self.points(Self.jaggedSamples())
        for lifted in [false, true] {
            let shaped = PenFeel.shapedPoints(written, settings: PenFeelSettings(), toolWidth: penWidth, lifted: lifted)
            XCTAssertEqual(shaped.map(\.location), written.map(\.location), "lifted: \(lifted)")
            let explicit = PenFeel.shapedPoints(written, settings: PenFeelSettings(stabilisation: 0), toolWidth: penWidth,
                                                lifted: lifted)
            XCTAssertEqual(explicit.map(\.size), shaped.map(\.size))
            XCTAssertEqual(explicit.map(\.azimuth), shaped.map(\.azimuth))
        }
        let points = Self.jagged()
        XCTAssertEqual(PenFeel.stabilised(points, level: 0), points)
    }

    func testOlderStoredSettingsHaveItOffAndAChosenLevelSurvivesARelaunch() throws {
        let old = try JSONDecoder().decode(ToolSettings.self, from: Data(#"{"penWidthIndex": 2}"#.utf8))
        XCTAssertEqual(old.penStabilisation, 0)
        let suite = "EmberPadTests.PenStabilisation.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let tools = ToolState(defaults: defaults)
        var applied = 0
        tools.onToolChange = { _ in applied += 1 }
        tools.setPenStabilisation(0.5)
        XCTAssertEqual(applied, 0, "the line is steadied by the page, so the PencilKit tool is unchanged")
        XCTAssertEqual(tools.settings.penFeel.stabilisation, 0.5)
        XCTAssertEqual(ToolState(defaults: defaults).settings.penStabilisation, 0.5)
    }

    func testOutOfRangeValuesAreRepaired() {
        var settings = ToolSettings()
        settings.penStabilisation = 3
        XCTAssertEqual(settings.normalized().penStabilisation, 1)
        settings.penStabilisation = -1
        XCTAssertEqual(settings.normalized().penStabilisation, 0)
        settings.penStabilisation = .nan
        XCTAssertEqual(settings.normalized().penStabilisation, 0)
    }

    // MARK: Live and landed strokes match

    func testTheLiveStrokeAndTheLiftedStrokeFollowTheSamePath() throws {
        let settings = PenFeelSettings(stabilisation: 1)
        let written = Self.points(Self.jaggedSamples())
        let live = PenFeel.shapedPoints(written, settings: settings, toolWidth: penWidth, lifted: false)
        let lifted = PenFeel.shapedPoints(written, settings: settings, toolWidth: penWidth, lifted: true)
        XCTAssertEqual(live.map(\.location), lifted.map(\.location), "The path does not move at lift")
        XCTAssertEqual(live.map(\.azimuth), lifted.map(\.azimuth), "The nib does not turn at lift")
        XCTAssertNotEqual(live.map(\.location), written.map(\.location), "and it is steadied")
    }

    func testTheStrokeAlreadyDrawnDoesNotMoveAsItGrows() {
        let settings = PenFeelSettings(stabilisation: 1)
        let written = Self.points(Self.jaggedSamples())
        let full = PenFeel.shapedPoints(written, settings: settings, toolWidth: penWidth, lifted: false)
        for count in [20, 60, 100] {
            let part = PenFeel.shapedPoints(Array(written.prefix(count)), settings: settings, toolWidth: penWidth,
                                            lifted: false)
            // The last point is the Pencil's own position and settles as the next samples arrive.
            for i in 0..<(count - 1) {
                XCTAssertEqual(part[i].location.x, full[i].location.x, accuracy: 1e-9, "point \(i) of \(count)")
                XCTAssertEqual(part[i].location.y, full[i].location.y, accuracy: 1e-9, "point \(i) of \(count)")
            }
        }
    }

    func testTheLivePenDrawsTheStrokeItLandsAs() throws {
        let settings = PenFeelSettings(stabilisation: 0.75)
        var pen = LivePenStrokes()
        pen.begin(page: 0, color: .emberPenBlack, toolWidth: penWidth, settings: settings,
                  samples: Self.jaggedSamples(), now: 0)
        let writing = try XCTUnwrap(pen.writing?.shaped)
        pen.lift(samples: [], now: 1)
        let landed = try XCTUnwrap(pen.landingStroke(id: try XCTUnwrap(pen.strokes.first?.id)))
        XCTAssertEqual(Array(writing.path).map(\.location), Array(landed.path).map(\.location),
                       "The ink drawn while writing is the ink that lands")
        // PencilKit keeps locations as Float32, so the lifted point is the Pencil's to within that rounding.
        let end = try XCTUnwrap(Array(landed.path).last?.location)
        let lifted = try XCTUnwrap(Self.jagged().last)
        XCTAssertEqual(end.x, lifted.x, accuracy: 1e-3, "and it ends where the Pencil lifted")
        XCTAssertEqual(end.y, lifted.y, accuracy: 1e-3, "and it ends where the Pencil lifted")
    }

    func testAPencilKitStrokeWithNoLiveSamplesIsSteadiedTheSameWay() throws {
        let settings = PenFeelSettings(stabilisation: 1)
        let written = Self.points(Self.jaggedSamples())
        let committed = PKStroke(ink: PKInk(.monoline, color: .black), path: PKStrokePath(controlPoints: written, creationDate: Date()))
        let reshaped = try XCTUnwrap(PenFeel.reshaped(committed, settings: settings, toolWidth: penWidth))
        let live = PenFeel.shapedPoints(written, settings: settings, toolWidth: penWidth, lifted: true)
        XCTAssertEqual(Array(reshaped.path).map(\.location), live.map(\.location))
    }

    func testAHeldLineOrShapeIsNeverSteadied() throws {
        let settings = PenFeelSettings(tipSharpness: 1, stabilisation: 1)
        XCTAssertEqual(settings.unstabilised.stabilisation, 0)
        XCTAssertEqual(settings.unstabilised.tipSharpness, 1)
        // A held straight line is the same line with stabilisation on or off.
        func heldLine(_ stabilisation: Double) throws -> [CGPoint] {
            var pen = LivePenStrokes()
            pen.begin(page: 0, color: .emberPenBlack, toolWidth: penWidth,
                      settings: PenFeelSettings(stabilisation: stabilisation), samples: Self.jaggedSamples(), now: 0)
            XCTAssertTrue(pen.holdStraight(page: 0))
            return Array(try XCTUnwrap(pen.writing?.stroke(lifted: true)?.path)).map(\.location)
        }
        XCTAssertEqual(try heldLine(1), try heldLine(0))
        // So is a held shape.
        let arc = (0...40).map { k -> CGPoint in
            let angle = CGFloat.pi * (200 + 140 * CGFloat(k) / 40) / 180
            return CGPoint(x: 300 + 250 * cos(angle), y: 650 + 250 * sin(angle))
        }
        let shape = try XCTUnwrap(ShapeRecognizer.heldShape(arc, lineLike: false))
        let held = try XCTUnwrap(HeldShape(shape: shape, samples: arc.map { LiveInkSample(location: $0, time: 0, force: 1) }))
        XCTAssertEqual(held.feel(settings).stabilisation, 0)
        XCTAssertEqual(held.feel(settings).tipSharpness, held.isClosed ? 0 : 1)
    }

    // MARK: A jagged line comes out smoother

    func testAJaggedLineComesOutSmoother() {
        let jagged = Self.jagged()
        let rough = Self.roughness(jagged)
        var last = rough
        for level in [0.25, 0.5, 0.75, 1.0] {
            let steadied = PenFeel.stabilised(jagged, level: level)
            let now = Self.roughness(steadied)
            XCTAssertLessThan(now, last, "Level \(level) is steadier than the one before")
            last = now
        }
        XCTAssertLessThan(last, rough / 3, "The strongest level irons most of the jag out")
    }

    func testTheInkStaysCloseToTheLineWrittenAndReachesThePencil() throws {
        // A straight diagonal line written at an even pace: the ink trails by about the stabilisation length, no more.
        let line = (0...200).map { CGPoint(x: 10 + CGFloat($0) * 0.5, y: 10 + CGFloat($0) * 0.25) }
        let steadied = PenFeel.stabilised(line, level: 1)
        XCTAssertEqual(steadied.first, line.first, "It starts where the Pencil went down")
        XCTAssertEqual(steadied.last, line.last, "It ends where the Pencil is")
        let reach = PenFeel.strongestStabilisationLength
        for i in 100..<(line.count - 1) {
            let trail = hypot(line[i].x - steadied[i].x, line[i].y - steadied[i].y)
            // Sampled, the trail is the length less half a step (here 0.56 pt), never more than the length.
            XCTAssertLessThanOrEqual(trail, reach, "The ink never trails by more than the length (\(i))")
            XCTAssertGreaterThan(trail, reach - 0.5, "A long even line is followed a fixed distance behind (\(i))")
            // On the line itself: steadying a straight line does not bend it.
            let off = abs((steadied[i].y - 10) - (steadied[i].x - 10) / 2)
            XCTAssertLessThan(off, 1e-6)
        }
        XCTAssertLessThanOrEqual(reach, 6, "The strongest level stays modest")
    }

    func testLevelsTrailInOrder() {
        let line = (0...200).map { CGPoint(x: CGFloat($0) * 0.5, y: 0) }
        var previous: CGFloat = 0
        for level in [0.25, 0.5, 0.75, 1.0] {
            let trail = line[150].x - PenFeel.stabilised(line, level: level)[150].x
            XCTAssertGreaterThan(trail, previous, "Level \(level)")
            previous = trail
        }
    }

    func testTinyAndDegenerateStrokesAreLeftAlone() {
        XCTAssertEqual(PenFeel.stabilised([], level: 1), [])
        let dot = [CGPoint(x: 5, y: 5)]
        XCTAssertEqual(PenFeel.stabilised(dot, level: 1), dot)
        let two = [CGPoint(x: 5, y: 5), CGPoint(x: 9, y: 5)]
        XCTAssertEqual(PenFeel.stabilised(two, level: 1), two)
        let still = Array(repeating: CGPoint(x: 5, y: 5), count: 6)
        XCTAssertEqual(PenFeel.stabilised(still, level: 1), still, "A Pencil held still stays put")
    }

    // MARK: Fixtures

    /// A left-to-right line with a hand's jitter: a wobble about 1.5 pt high every few samples, over a gentle curve.
    static func jagged() -> [CGPoint] {
        (0..<140).map { i -> CGPoint in
            let x: CGFloat = 20 + CGFloat(i) * 1.5
            let side: CGFloat = i % 2 == 0 ? 1.2 : -1.2
            let extra: CGFloat = i % 5 == 0 ? 0.8 : 0
            let curve: CGFloat = 8 * sin(CGFloat(i) / 20)
            return CGPoint(x: x, y: 100 + curve + side + extra)
        }
    }

    static func jaggedSamples() -> [LiveInkSample] { samples(jagged()) }

    static func samples(_ locations: [CGPoint]) -> [LiveInkSample] {
        locations.indices.map { i in
            LiveInkSample(location: locations[i], time: 10 + Double(i) / 240, force: 1, azimuth: .pi / 4, altitude: .pi / 3)
        }
    }

    static func points(_ samples: [LiveInkSample]) -> [PKStrokePoint] {
        samples.map { s in
            PKStrokePoint(location: s.location, timeOffset: s.time - 10, size: CGSize(width: 2, height: 2), opacity: 1,
                          force: s.force, azimuth: s.azimuth, altitude: s.altitude, secondaryScale: 1)
        }
    }

    /// The sum of how much the line's direction changes at each point: smaller for a steadier line.
    static func roughness(_ line: [CGPoint]) -> CGFloat {
        guard line.count > 2 else { return 0 }
        var total: CGFloat = 0
        for i in 1..<(line.count - 1) {
            let dx: CGFloat = line[i + 1].x - 2 * line[i].x + line[i - 1].x
            let dy: CGFloat = line[i + 1].y - 2 * line[i].y + line[i - 1].y
            total += hypot(dx, dy)
        }
        return total
    }
}
