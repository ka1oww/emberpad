import EmberSyncKit
import PencilKit
import XCTest
@testable import EmberPad

/// EP239: whether saving while the writing goes on holds up the pen. Thirty seconds of writing without a pause, in the
/// normal pen, on an A3 page that already holds 1,600 strokes, in a real library, so the saves are the app's own. It runs
/// only from `scripts/device-save-lag.sh`, in the stress test's own app, three times with the save on and three with it
/// off; `scripts/save_lag_report.py` sets the runs side by side.
@MainActor
final class DeviceSaveLagTests: XCTestCase {
    /// "on" or "off": whether ink is saved during unbroken writing. The script passes it as
    /// `TEST_RUNNER_EMBERPAD_STRESS_SAVE_WHILE_WRITING`.
    static let saveKey = "EMBERPAD_STRESS_SAVE_WHILE_WRITING"
    static let seconds: Double = 30
    static let strokesOnThePage = 1600

    override func setUp() async throws {
        try await super.setUp()
        try XCTSkipUnless(StressGate.enabled, "the save lag check runs only from scripts/device-save-lag.sh (\(StressGate.environmentKey)=1)")
        try XCTSkipUnless(StressGate.hostIsSeparate, "refusing to run inside \(StressGate.hostBundleID)")
        continueAfterFailure = true
        UserDefaults.standard.set(false, forKey: NewInkSetting.defaultsKey)
    }

    func testUnbrokenWritingOnAFullA3Page() throws {
        let setting = try XCTUnwrap(ProcessInfo.processInfo.environment[Self.saveKey], "\(Self.saveKey) is not set")
        XCTAssertTrue(["on", "off"].contains(setting), "\(Self.saveKey) is \(setting)")
        let saving = setting == "on"

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ep239-\(UUID().uuidString)", isDirectory: true)
        let made = try SavedWorksheet.make(in: root, pdf: PaperTemplateRenderer.pdfData(for: .a3Squared), pages: 1)
        let ink = StressInk.bystanders() + Self.fullPage()
        made.session.saveTiming = InkSaveTiming(deadline: saving ? InkSaveTiming().deadline : nil)
        var saves: [InkSave] = []
        made.session.inkDidSave = { saves.append($0) }
        made.session.update(PKDrawing(strokes: ink), page: 0)
        // Worked out before the writing: it would hold up the main thread between strokes. The curve is all turns, where
        // the Pencil goes at a third of `speed`, so a stroke takes about a quarter of a second.
        let cells = Self.cells.enumerated().map { n, origin in
            StressInk.samples(StressInk.squiggle(at: origin, seed: n), speed: 640, seed: UInt64(n))
        }
        let page = try StressPage(session: made.session, root: root)
        // The page's own ink is saved before the writing begins.
        let ready = Date().addingTimeInterval(10)
        while made.session.hasUnsavedInk, Date() < ready { StressPage.pump(0.05) }
        saves = []
        let scenario = try StressScenario(tool: "saveWhileWriting.\(setting)", title: "Unbroken writing on a full A3 page, save \(setting)",
                                          self, ownPage: page)
        scenario.sampler.takesEvidence = false
        scenario.note("\(ink.count) strokes on the page; PencilKit's record saves held off: \(PencilKitRecord.savesHeldOff)")
        let shown = scenario.shownPart()
        scenario.check("the writing is where the screen shows it", !shown.isNull && shown.insetBy(dx: 0, dy: 4).contains(Self.band),
                       "writing \(Self.band), shown \(shown)")

        // MARK: The writing
        var memory = [MemoryStaysBoundedTests.footprintMB()]
        var written: [Int] = []
        let began = CACurrentMediaTime()
        while CACurrentMediaTime() - began < Self.seconds, written.count < cells.count {
            let n = written.count
            written.append(scenario.pen(cells[n], "stroke \(n + 1)"))
            StressPage.pump([0.03, 0.06, 0.012, 0.09][n % 4])
            if n % 10 == 9 { memory.append(MemoryStaysBoundedTests.footprintMB()) }
        }
        let ended = CACurrentMediaTime()
        let during = saves.filter { $0.began < ended }
        StressPage.pump(0.3)
        memory.append(MemoryStaysBoundedTests.footprintMB())
        scenario.check("the writing went on for \(Int(Self.seconds)) s", ended - began >= Self.seconds,
                       String(format: "%d strokes in %.1f s, room for %d", written.count, ended - began, cells.count))

        // MARK: What the saves cost
        for (n, save) in during.enumerated() {
            scenario.note(String(format: "save %d: %.0f ms (encode %.0f ms, write %.0f ms), %.2f MB, begun %.2f s into the writing", n + 1,
                                 (save.finished - save.began) * 1000, (save.encoded - save.began) * 1000,
                                 (save.finished - save.encoded) * 1000, Double(save.bytes) / 1_000_000, save.began - began), timed: false)
        }
        scenario.metrics["saves"] = Double(during.count)
        scenario.metrics["saveMaxMs"] = (during.map { $0.finished - $0.began }.max() ?? 0) * 1000
        scenario.metrics["saveMaxMB"] = Double(during.map(\.bytes).max() ?? 0) / 1_000_000
        scenario.metrics["memoryStartMB"] = memory.first
        scenario.metrics["memoryPeakMB"] = memory.max()
        scenario.metrics["memoryEndMB"] = memory.last
        scenario.metrics["strokesWritten"] = Double(written.count)
        let expected = saving ? Int(Self.seconds / 5) - 1 : 0
        scenario.check(saving ? "ink was saved while the writing went on" : "nothing was saved while the writing went on",
                       saving ? during.count >= expected && during.count <= expected + 1 : during.isEmpty,
                       "\(during.count) saves in \(Int(ended - began)) s of writing")

        func inASave(_ from: CFTimeInterval, _ to: CFTimeInterval) -> Bool { during.contains { $0.began < to && $0.finished > from } }
        var frames = (save: [Double](), rest: [Double]())
        for (gap, end) in zip(scenario.sampler.appFrameGaps, scenario.sampler.appFrameTimes) where end > began && end <= ended {
            if inASave(end - gap, end) { frames.save.append(gap) } else { frames.rest.append(gap) }
        }
        var waits = (save: [Double](), rest: [Double]())
        var slow: [(label: String, down: CFTimeInterval, seen: CFTimeInterval)] = []
        for id in written {
            guard let mark = scenario.sampler.mark(id) else { continue }
            for case let (drawn?, seen?) in zip(mark.drawnAt, mark.firstSeen) {
                if inASave(drawn, max(seen, drawn)) { waits.save.append(max(0, seen - drawn)) } else { waits.rest.append(max(0, seen - drawn)) }
            }
            // The stroke's slowest point.
            let worst = zip(mark.drawnAt, mark.firstSeen).compactMap { drawn, seen in drawn.flatMap { d in seen.map { (d, $0) } } }
                .max { $0.1 - $0.0 < $1.1 - $1.0 }
            if let worst, worst.1 - worst.0 > StressBounds.penToInkP95 { slow.append((mark.label, worst.0, worst.1)) }
        }
        // What was going on at each slow point: how long after a save, and whether a frame was held up, by the app or by
        // the sampler's own reading.
        scenario.metrics["slowStrokes"] = Double(slow.count)
        for point in slow {
            let held = zip(zip(scenario.sampler.frameGaps, scenario.sampler.appFrameGaps), scenario.sampler.appFrameTimes)
                .filter { $0.1 > point.down && $0.1 - $0.0.0 < point.seen }.map(\.0)
            let save = during.last { $0.began < point.seen }
            scenario.note(String(format: "slow ink: %@, %.0f ms, %.2f s into the writing, %@; longest frame then %.0f ms, %.0f ms without the sampler",
                                 point.label, (point.seen - point.down) * 1000, point.down - began,
                                 save.map { String(format: "%.2f s after a save began", point.down - $0.began) } ?? "no save before it",
                                 (held.map(\.0).max() ?? 0) * 1000, (held.map(\.1).max() ?? 0) * 1000), timed: false)
        }
        func p95(_ values: [Double]) -> Double { values.isEmpty ? 0 : values.sorted()[min(values.count - 1, values.count * 95 / 100)] }
        for (name, values) in [("frameGapSave", frames.save), ("frameGapRest", frames.rest), ("penToInkSave", waits.save), ("penToInkRest", waits.rest)] {
            scenario.metrics["\(name)P95Ms"] = p95(values) * 1000
            scenario.metrics["\(name)MaxMs"] = (values.max() ?? 0) * 1000
            scenario.metrics["\(name)Count"] = Double(values.count)
        }
        if saving {
            // One display frame's room on the p95; on the longest, two 60 Hz frames, since a save spans only a few frames.
            let frame = 1 / Double(max(UIScreen.main.maximumFramesPerSecond, 60))
            let worst = frames.save.max() ?? 0, usual = frames.rest.max() ?? 0
            scenario.check("frames during a save are no worse than the rest",
                           !frames.save.isEmpty && p95(frames.save) <= p95(frames.rest) + frame && worst <= max(usual, 2.0 / 60),
                           String(format: "during a save p95 %.1f ms, longest %.1f ms over %d frames; the rest p95 %.1f ms, longest %.1f ms over %d",
                                  p95(frames.save) * 1000, worst * 1000, frames.save.count, p95(frames.rest) * 1000, usual * 1000, frames.rest.count))
        }
        scenario.finish(expectedStrokes: [0: ink.count + written.count])
        try StressRun.attach(to: self)
    }

    // MARK: The page

    /// Where the writing goes: bare paper, so the frame sampler reads nothing there but the new ink, high enough on the
    /// page that an iPad in landscape shows it.
    static let band = CGRect(x: 40, y: 300, width: 762, height: 184)

    /// The places written in, a hand's row at a time: 26 pt squiggles, 8 pt either side of their line.
    static let cells: [CGPoint] = (0..<6).flatMap { row in
        (0..<21).map { column in CGPoint(x: 48 + CGFloat(column) * 35, y: 316 + CGFloat(row) * 30) }
    }

    /// `strokesOnThePage` letters in the pen's own form, in rows over the whole A3 page but for the band written in and
    /// the first lines, which hold the handwriting every scenario watches.
    static func fullPage() -> [PKStroke] {
        var random = InkEngineSynthetic.Random(state: 239)
        let rows = Array(stride(from: CGFloat(150), through: 282, by: 22)) + Array(stride(from: CGFloat(516), through: 1170, by: 22))
        let began = Date(timeIntervalSince1970: 1_766_000_000)
        var strokes: [PKStroke] = []
        for y in rows {
            var x: CGFloat = 40
            while x < 790, strokes.count < strokesOnThePage {
                let width = 7 + random.next() * 7
                strokes.append(InkEngineSynthetic.penStroke(InkEngineSynthetic.letter(at: CGPoint(x: x, y: y), width: width, random: &random),
                                                            width: 2.5, date: began.addingTimeInterval(Double(strokes.count))))
                x += width + (strokes.count % 4 == 0 ? 9 : 1.5)
            }
        }
        precondition(strokes.count == strokesOnThePage, "the rows hold \(strokes.count) strokes")
        return strokes
    }
}
