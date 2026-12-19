import XCTest
import PencilKit
@testable import EmberPad

/// EP224: a graph drawn over its own axes stays as ink. A sine, cosine or zigzag drawn across an x-axis turns back at
/// every peak and crosses the axis with every half period, so before EP224 it read as a scribble going through ink and
/// erased the axes, the ticks and labels and any curve already drawn: 1,013 of 1,440 such graphs did. Scribbles over
/// writing beside long ink (a ruled line, an upright line, lines of writing) or on a drawn line still erase. Every page and stroke is
/// synthetic (`ScribbleFixtures`).
@MainActor
final class ScribbleGraphsStayTests: XCTestCase {
    private typealias F = ScribbleFixtures

    /// The graphs of `wave` over every kind of paper that erase something, judged on the whole stroke.
    private static func erasing(_ wave: F.Wave) -> [String] {
        F.GraphPaper.allCases.flatMap { paper in
            F.graphs(wave, over: paper).compactMap { c -> String? in
                let erased = ScribbleErase.erasedIndices(scribble: ScribbleErase.resampled(c.stroke), in: c.page)
                return erased.isEmpty ? nil : "\(c.name): erased \(erased)"
            }
        }
    }

    func testSinesAndCosinesOverTheirAxesStayAsInk() {
        // 8 to 20 cm wide, ±1 to ±4 cm, 2 to 4 periods, slow and fast, over blank paper, bare axes, axes with ticks
        // and labels, and axes with a curve already drawn.
        XCTAssertEqual(F.GraphPaper.allCases.map { F.graphs(.sine, over: $0).count }.reduce(0, +), 384)
        XCTAssertEqual(Self.erasing(.sine), [])
        XCTAssertEqual(Self.erasing(.cosine), [])
    }

    func testZigzagGraphsOverTheirAxesStayAsInk() {
        // One tight zigzag, 8 cm wide and ±4 cm high over four periods, drawn right over the sine already there, still
        // scribbles over it closely enough to read as a scribble.
        let erasing = Self.erasing(.zigzag)
        XCTAssertLessThanOrEqual(erasing.count, 1, erasing.joined(separator: "\n"))
        XCTAssertTrue(erasing.allSatisfy { $0.contains("over axes and a curve already drawn") }, erasing.joined(separator: "\n"))
    }

    func testSawtoothAndDampedGraphsMostlyStayAsInk() {
        // A short, tall damped wave packs its swings into a centimetre or two over the axis and the curve it crosses,
        // and a short, flat sawtooth runs its four teeth over the ticks: those few still read as scribbles. Before
        // EP224, 180 sawtooths and 53 damped waves of these erased.
        let sawtooth = Self.erasing(.sawtooth), damped = Self.erasing(.damped)
        XCTAssertLessThanOrEqual(sawtooth.count, 4, sawtooth.joined(separator: "\n"))
        XCTAssertLessThanOrEqual(damped.count, 18, damped.joined(separator: "\n"))
    }

    func testAGraphIsNeverTakenForADrawingOnBlankPaper() {
        for wave in F.Wave.allCases {
            for c in F.graphs(wave, over: .blank) {
                XCTAssertEqual(ScribbleErase.judge(scribble: ScribbleErase.resampled(c.stroke), in: c.page), .nothing, c.name)
            }
        }
    }

    func testScribblesOverWritingBesideLongInkStillErase() {
        // Zigzags, loops, scrubs and messy scrubs over six words, in print and joined up, at four sizes, alone, over a
        // ruled line, beside an upright line and between two lines of writing: none is taken for a drawing, and each
        // erases what it did before EP224 (1,360 of the 1,536 the whole word, the rest less or more of it).
        let cases = F.scribblesBesideLongInk
        XCTAssertEqual(cases.count, 1536)
        var drawings: [String] = []
        var wholeWord = 0
        for c in cases {
            let verdict = ScribbleErase.judge(scribble: ScribbleErase.resampled(c.stroke), in: c.page)
            if verdict.drawing { drawings.append(c.name) }
            if Set(c.erases).isSubset(of: Set(verdict.erased)) { wholeWord += 1 }
        }
        XCTAssertEqual(drawings, [])
        XCTAssertGreaterThanOrEqual(wholeWord, 1360)
    }

    func testScribblesOverLettersOnADrawnLineStillErase() {
        // A letter or short word written on a drawn line and scrubbed out: the scribble crosses the line once each pass,
        // as a sine crosses its axis, but it scribbles over the letters, not the line. None is taken for a drawing, and
        // each erases what it did before EP224 (1,353 of the 1,600 every letter).
        let cases = F.scribblesOverLettersOnALine
        XCTAssertEqual(cases.count, 1600)
        var drawings: [String] = []
        var allLetters = 0
        for c in cases {
            let verdict = ScribbleErase.judge(scribble: ScribbleErase.resampled(c.stroke), in: c.page)
            if verdict.drawing { drawings.append(c.name) }
            if Set(c.erases).isSubset(of: Set(verdict.erased)) { allLetters += 1 }
        }
        XCTAssertEqual(drawings, [])
        XCTAssertGreaterThanOrEqual(allLetters, 1353)
    }

    func testAScribbleOverAnEarlierScribbleAndTheWritingAroundItErases() {
        // The captain's recording (EP108): a long zigzag left on the first of two lines of writing, then a tall
        // zigzag drawn over both lines. The long zigzag is long ink, but it is itself a scribble's shape, not an axis:
        // the tall zigzag erases it with the writing, every part of the way from its first outline to the lift.
        for c in ScribbleOutlineSteadyTests.tallSlantedZigzags {
            let longZigzag = c.page.count - 1
            let whole = ScribbleErase.judge(scribble: ScribbleErase.resampled(c.stroke), in: c.page)
            XCTAssertFalse(whole.drawing, c.name)
            XCTAssertTrue(whole.erased.contains(longZigzag), "\(c.name): erased \(whole.erased)")
            for end in stride(from: 9, through: c.stroke.count, by: 2) {
                let part = ScribbleErase.judge(scribble: ScribbleErase.resampled(Array(c.stroke.prefix(end))), in: c.page)
                if part.drawing { XCTFail("\(c.name), first \(end) samples: taken for a drawing"); break }
            }
        }
    }

    // MARK: - Drawn live

    func testAGraphDrawnLiveOverItsAxesErasesNothingAtTheLift() {
        // The preview judges the stroke as it grows, so part way through a graph can read as a scribble for a moment
        // and be outlined. At the lift the whole graph is judged, and a graph taken for a drawing keeps nothing it
        // outlined on the way: it stays as drawn, the axes and the curve with it. These short, tall graphs drawn over
        // a curve are the ones that end on an outline, which the lift kept before.
        let names = ["sine 8 cm by ±4 cm, 2 periods, 500 pt/s", "sine 8 cm by ±4 cm, 2 periods, 1200 pt/s",
                     "sine 8 cm by ±4 cm, 4 periods, 500 pt/s", "zigzag 8 cm by ±4 cm, 2 periods, 500 pt/s"]
        let cases = (F.graphs(.sine, over: .curve) + F.graphs(.zigzag, over: .curve)).filter { c in names.contains { c.name.hasPrefix($0 + ",") } }
        XCTAssertEqual(cases.count, names.count)
        var failures: [String] = []
        var outlinedAtTheEnd = 0
        for c in cases {
            let ink = ScribbleInk(ScribblePreviewTests.strokes(c.page))
            let preview = ScribblePreview(page: 0, samples: [c.stroke[0]])
            var index = 1
            while index < c.stroke.count {
                let end = min(index + 4, c.stroke.count)
                preview.append(Array(c.stroke[index..<end]))
                index = end
                preview.update(ink: ink)
            }
            if !preview.erased.isEmpty { outlinedAtTheEnd += 1 }
            let atLift = preview.finish(ink: ink)
            if !atLift.isEmpty { failures.append("\(c.name): erased \(atLift) at the lift") }
        }
        XCTAssertEqual(failures, [])
        XCTAssertGreaterThan(outlinedAtTheEnd, 0, "some end on an outline, and the lift drops it")
    }

    func testAScribbleOverAWordStillErasesAtTheLift() {
        // Only a whole stroke taken for a drawing drops the outline at the lift: a scribble over a word erases it.
        let word = F.handwriting("dogs", at: CGPoint(x: 120, y: 300))
        let ink = ScribbleInk(ScribblePreviewTests.strokes(word))
        let box = F.box(word)
        let stroke = F.pencil(F.zigzag(from: box.minX - 3, to: box.maxX + 3, top: 296, bottom: 324, peaks: 6), speed: 900, seed: 9)
        let preview = ScribblePreview(page: 0, samples: stroke)
        preview.update(ink: ink)
        XCTAssertEqual(preview.finish(ink: ink), Array(word.indices))
    }
}
