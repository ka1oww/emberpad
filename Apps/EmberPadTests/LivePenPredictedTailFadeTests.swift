import PencilKit
import XCTest
@testable import EmberPad

/// EP218: the guessed ink beyond the last real Pencil sample is drawn fainter, and fainter the further it reaches, so a
/// wrong guess at a sharp corner or a stroke end is not a dark flick. The lifted stroke has no guess and is unchanged.
final class LivePenPredictedTailFadeTests: XCTestCase {
    private func sample(_ x: CGFloat, _ time: TimeInterval) -> LiveInkSample {
        LiveInkSample(location: CGPoint(x: x, y: 100), time: time, force: 0.5)
    }

    private func written(predicted: Int) -> LivePenStrokes.Stroke {
        var pen = LivePenStrokes()
        pen.begin(page: 0, color: .black, toolWidth: 4, settings: PenFeelSettings(),
                  samples: (0..<5).map { sample(CGFloat($0) * 10, Double($0) * 0.01) }, now: 0)
        pen.extend(samples: [], predicted: (0..<predicted).map { sample(50 + CGFloat($0) * 10, 0.05 + Double($0) * 0.01) })
        return pen.strokes[0]
    }

    private func opacities(_ stroke: PKStroke) -> [CGFloat] {
        stroke.path.map(\.opacity)
    }

    /// PencilKit keeps opacity in fixed point, so a full opacity reads back as 0.99998.
    private func assertFull(_ values: [CGFloat], _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(values.count, values.filter { $0 > 0.999 }.count, message, file: file, line: line)
    }

    func testPredictedPointsFallInOpacityAndRealPointsKeepFull() throws {
        let live = try XCTUnwrap(written(predicted: 4).stroke(lifted: false))
        let values = opacities(live)
        XCTAssertEqual(values.count, 9)
        assertFull(Array(values.prefix(5)), "real samples are drawn at full opacity")
        let tail = Array(values.suffix(4))
        XCTAssertTrue(tail.allSatisfy { $0 < 1 && $0 > 0 }, "predicted points are fainter than real ink")
        XCTAssertEqual(tail, tail.sorted(by: >), "and fall away along the guess")
        XCTAssertLessThan(tail[3], tail[0])
    }

    func testLiftedStrokeIsExactlyAsWithoutPrediction() throws {
        let withGuess = written(predicted: 4)
        let without = written(predicted: 0)
        let lifted = try XCTUnwrap(withGuess.stroke(lifted: true))
        let plain = try XCTUnwrap(without.stroke(lifted: true))
        assertFull(opacities(lifted))
        XCTAssertEqual(lifted.path.count, 5, "the lifted stroke has no predicted points")
        XCTAssertEqual(lifted.path.map(\.location), plain.path.map(\.location))
        XCTAssertEqual(lifted.path.map(\.size), plain.path.map(\.size))
        XCTAssertEqual(opacities(lifted), opacities(plain))
    }

    func testStrokeWithNoGuessIsAtFullOpacity() throws {
        let live = try XCTUnwrap(written(predicted: 0).stroke(lifted: false))
        assertFull(opacities(live))
    }
}
