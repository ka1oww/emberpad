import EmberSyncKit
import IOSurface
import PencilKit
import SwiftUI
import UIKit
import XCTest
@testable import EmberPad

// EP110: the harness for `DeviceDrawingStressTests`, the drawing stress test firstmate runs on the teacher's iPad with
// `scripts/device-stress-test.sh`. It writes on a worksheet with stand-in Pencil touches at the Pencil's own rate,
// reads what PencilKit has actually drawn on every display frame (the IOSurfaces of the page's tiles and of the live
// pen's layers), and measures how long ink takes to appear, how long the main thread stalls, and whether ink once
// drawn ever leaves the screen. Everything it writes is in a temporary library of its own; nothing here reads or
// changes the app's library.

// MARK: - Gate, bounds and run facts

enum StressGate {
    /// The test runs only when this is "1" in the test process. The script passes it as `TEST_RUNNER_EMBERPAD_STRESS`.
    static let environmentKey = "EMBERPAD_STRESS"
    /// Where a Simulator run also copies its summary (a device cannot write to the Mac). Optional.
    static let outputKey = "EMBERPAD_STRESS_OUTPUT"
    /// The bundle suffix the script gives the stress test's own host app, so the installed Ember Slate is never
    /// replaced and its library is never in reach.
    static let hostSuffix = ".stresstest"

    static var enabled: Bool { ProcessInfo.processInfo.environment[environmentKey] == "1" }

    /// "landscape" lays the stress page out in a window of the screen's landscape shape, as wide as the screen and
    /// as tall as the screen turned on its side would be at that width, so the page shows as little of itself as on
    /// an iPad standing in landscape; unset, the page fills the screen as the iPad is held. The Simulator's iPad
    /// starts in portrait, where the whole page shows, and iPadOS does not let a test turn it; the teacher's iPad
    /// stands in landscape, where only the page's top part shows (EP122). The script passes it as
    /// `TEST_RUNNER_EMBERPAD_STRESS_ORIENTATION`.
    static let orientationKey = "EMBERPAD_STRESS_ORIENTATION"
    /// "1" runs the whole test with "New ink (beta)" on (`NewInkSetting`), in the stress app's own settings; otherwise it is
    /// off. The script passes it as `TEST_RUNNER_EMBERPAD_STRESS_NEW_INK`.
    static let newInkKey = "EMBERPAD_STRESS_NEW_INK"
    static var newInk: Bool { ProcessInfo.processInfo.environment[newInkKey] == "1" }
    /// "1" keeps the class view showing the page through every scenario, as in a lesson (EP228): it draws the page's ink
    /// again after each stroke that lands. The script passes it as `TEST_RUNNER_EMBERPAD_STRESS_CLASS_VIEW`.
    static let classViewKey = "EMBERPAD_STRESS_CLASS_VIEW"
    static var classView: Bool { ProcessInfo.processInfo.environment[classViewKey] == "1" }
    /// The class view's window: a Full HD projector's, at one pixel a point as an external screen has.
    static let projector = CGSize(width: 1920, height: 1080)
    static var landscape: Bool { ProcessInfo.processInfo.environment[orientationKey] == "landscape" }

    /// The stress page's window frame on a screen of `bounds`.
    static func windowFrame(in bounds: CGRect, landscape: Bool = landscape) -> CGRect {
        guard landscape, bounds.height > bounds.width else { return bounds }
        return CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: (bounds.width * bounds.width / bounds.height).rounded())
    }

    /// How far above the screen's bottom edge the lowest row of writing sits, clear of its ink and the sampler's
    /// inset.
    static let rowMargin: CGFloat = 30

    /// The heights `ys` of a scenario's rows of writing, laid out for a page the screen shows whole (an iPad in
    /// portrait). Where the lowest would sit below `floor` (an iPad on its stand in landscape shows only the page's top
    /// half), the rows below the first close up, in proportion, so the lowest sits at `floor`: ink written where the
    /// screen does not show it cannot be seen to land (EP122). Where they fit, they are kept as they are. `below` is how
    /// far under each row the scenario writes more ink (EP132: the strokes written straight after an erase); the rows
    /// close up until that ink, too, sits no lower than `floor`.
    static func fit(_ ys: [CGFloat], below: CGFloat = 0, above floor: CGFloat) -> [CGFloat] {
        let floor = floor - below
        guard let top = ys.min(), let bottom = ys.max(), bottom > top, bottom > floor else { return ys }
        let scale = max(0, floor - top) / (bottom - top)
        return ys.map { top + ($0 - top) * scale }
    }

    static var isSimulator: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }

    static var hostBundleID: String { Bundle.main.bundleIdentifier ?? "unknown" }
    static var hostIsSeparate: Bool { hostBundleID.hasSuffix(hostSuffix) }
}

/// The bounds the stress test holds the app to. Each is stated in the summary beside what was measured.
enum StressBounds {
    /// From a Pencil sample to the first display frame whose pixels show ink there.
    static let penToInkP95: Double = 0.050
    static let penToInkMax: Double = 0.120
    /// The longest gap between two display frames while a burst is written: the main thread's worst stall.
    static let longestFrameGap: Double = 0.100
    /// From the lift of a scribble, an eraser sweep or an undo tap to the frame where the ink it takes is gone.
    static let removal: Double = 0.150
    /// From the start of the pause in the writing to the frame where the stroke is drawn by the page itself (the live
    /// pen's layer has handed it over). The pen's swaps wait for a pause on purpose (`InkLandingTiming.pause`), and
    /// until then the live pen draws the stroke, so the clock starts at the last Pencil lift before the page drew it,
    /// not at the stroke's own lift (EP115, the captain's decision): a burst written without a pause is not a late
    /// landing. A stroke the page never draws still fails, and so does landed ink that leaves the screen.
    static let landing: Double = 3.0
    /// Landed ink missing for this long or less (four frames at 60 Hz) is reported as a blip, not failed on. Checked
    /// against recordings of the Simulator's screen: of 213 runs longer than this the sampler reported, 208 showed on
    /// the screen; of 33 this short, 2 did. A tile PencilKit is redrawing can read bare for a frame or two that the
    /// screen never showed.
    static let blip: Double = 0.070
    /// EP126: the longest gap between two display frames while the lasso's outline is drawn and while a selection is
    /// dragged or resized: a 60 Hz frame and one frame budget more, so no stall over one frame budget.
    static let lassoFrameGap: Double = 2.0 / 60
    /// EP126: the longest gap between two display frames at the lasso's single moments: the lift that selects, and a
    /// drag's pick-up and drop.
    static let lassoMoment: Double = 0.100
    /// EP126: the most drawings a page is given through one drag or resize of a selection: one to pick it up and one to
    /// drop it, never one per move.
    static let lassoPageDrawings = 2
    /// EP151: the longest gap between two display frames around a page boundary passing while a finger scrolls the
    /// pages: two 60 Hz frames (33 ms), so a crossing never holds the page back behind the finger for longer.
    static let scrollCrossingFrameGap: Double = 2.0 / 60
    /// EP151: what the worksheet may do on the main thread when a finger touches down on a page, from its hit test to
    /// the window handing the touch on, before the scroll can start.
    static let fingerTouchDown: Double = 0.008

    static var summary: [String: Double] {
        ["penToInkP95Ms": penToInkP95 * 1000, "penToInkMaxMs": penToInkMax * 1000,
         "longestFrameGapMs": longestFrameGap * 1000, "removalMs": removal * 1000, "landingMs": landing * 1000,
         "blipMs": blip * 1000, "lassoFrameGapMs": lassoFrameGap * 1000, "lassoMomentMs": lassoMoment * 1000,
         "lassoPageDrawings": Double(lassoPageDrawings), "scrollCrossingFrameGapMs": scrollCrossingFrameGap * 1000,
         "fingerTouchDownMs": fingerTouchDown * 1000]
    }
}

// MARK: - Results

struct StressCheck: Codable {
    let name: String
    let passed: Bool
    let detail: String
    /// Reported, but not failed on: the reading cannot yet be told from the sampler's own error (see `StressBounds.blip`).
    var advisory: Bool?

    var holds: Bool { passed || advisory == true }
}

struct StressHiddenRun: Codable {
    let mark: String
    /// Seconds since the scenario began.
    let start: Double
    let durationMs: Double
    let frames: Int
    /// The largest share of the mark's sample points not drawn in any one frame of the run.
    let worstHiddenFraction: Double
    /// What the app's model held for the page when the run began: why the pixels were missing.
    let model: String
    let evidence: String?
    /// Where the hidden points were on the screen when the run began, in window points [x, y, width, height]:
    /// the place to look in a recording of the screen.
    var screen: [Double]? = nil
}

struct StressRemoval: Codable {
    let mark: String
    let how: String
    /// Seconds since the scenario began: the lift that removed it.
    let lift: Double
    /// From the lift to the first frame without it; nil if it never left.
    let goneMs: Double?
    /// From the lift to its coming back on screen, if it did.
    let cameBackMs: Double?
    /// Where it was on the screen, in window points [x, y, width, height].
    let screen: [Double]?
    /// From the lift to the first frame it was away, also when it came back after that (EP237).
    var firstGoneMs: Double? = nil
    /// The same three as the sampler read them before EP237, without waiting for the GPU and without the erase's patches.
    var earlierGoneMs: Double? = nil
    var earlierFirstGoneMs: Double? = nil
    var earlierCameBackMs: Double? = nil
    /// From the lift to the first frame a patch of the erase stood over any of it, and to the first frame none did.
    var patchUpMs: Double? = nil
    var patchDownMs: Double? = nil
    /// Every frame on which either reading, or the patches over it, changed; from its writing for ink that is followed.
    var steps: [StressRemovalStep]? = nil
    /// Followed ink only: from the lift that removed it back to its own lift, to the first frame it showed (its landing,
    /// for ink PencilKit draws while it is written), and to the start of the sweep.
    var writtenMs: Double? = nil
    var firstShownMs: Double? = nil
    var sweepMs: Double? = nil
    /// Followed ink only: every stall of the scenario over `StressBounds.longestFrameGap`, as [from, to] from the lift
    /// that removed it, so a reading taken across one can be told (the check itself names only the longest).
    var stalls: [[Double]]? = nil
}

/// What a frame showed of ink that is meant to go (EP237), kept when it differs from the frame before.
struct StressRemovalStep: Codable {
    /// From the lift that removed it; the sampler keeps it since the scenario began until then.
    var ms: Double
    /// Of `points` read on this frame, how many show ink on the screen, how many the earlier reading took for ink, and
    /// how many a patch of the erase stands over.
    let shown: Int
    let earlier: Int
    let patched: Int
    let points: Int
    /// Why the two readings differ, if they do (`StressFrameSampler.difference`).
    let why: String?
    /// How many of `shown` were taken from the page's drawing, not read from pixels (`StressFrameSampler.metalDraws`).
    var modelled = 0
    /// How many the page and the canvas it was written on both draw: a highlight there is darker.
    var twice = 0
    /// Where any of it is bare: what the canvas it was written on does there (`StressFrameSampler.copyState`).
    var copy: String? = nil
    /// Followed ink only, at each of its points (EP236): how strong it is on the page's own tiles (the highest alpha, 0
    /// under a patch), how many of those tiles lie over the point, and how strong it is on the canvas it was written on
    /// (0 where that is hidden or masked). A highlight the page draws twice reads darker than it settles at; one the
    /// page and the canvas both draw reads in both.
    var pageAlpha: [Int]? = nil
    var pageTiles: [Int]? = nil
    var copyAlpha: [Int]? = nil

    func isSame(as other: StressRemovalStep) -> Bool {
        pageAlpha == other.pageAlpha && pageTiles == other.pageTiles && copyAlpha == other.copyAlpha && shown == other.shown && earlier == other.earlier && patched == other.patched && points == other.points && why == other.why
            && modelled == other.modelled && twice == other.twice && copy == other.copy
    }
}

/// One of the ink engine's readings beside its pass mark (EP223), for the summary's own table.
struct StressReading: Codable {
    let name: String
    let value: String
    let passMark: String
    let passed: Bool?
}

struct StressToolResult: Codable {
    let tool: String
    let title: String
    var passed: Bool
    var checks: [StressCheck]
    var metrics: [String: Double]
    var hiddenRuns: [StressHiddenRun]
    /// Ink the test removed on purpose: when it left the screen, and whether it came back.
    var removals: [StressRemoval] = []
    var notes: [String]
    var evidence: [String]
    var durationSeconds: Double
    /// The ink engine's scenarios only (EP223).
    var readings: [StressReading]?
}

struct StressSummary: Codable {
    struct Device: Codable {
        let model: String
        let name: String
        let system: String
        let simulator: Bool
        let screenScale: Double
        let maximumFramesPerSecond: Int
        let screenPoints: [Double]
    }

    struct Sampler: Codable {
        let mode: String
        let selfCheck: String
        let rowsTopDown: Bool
    }

    var schema = "emberpad.device-stress/1"
    let runID: String
    let startedAt: Date
    var finishedAt: Date
    let device: Device
    let hostBundleID: String
    let hostIsSeparate: Bool
    let macSync: String
    let library: String
    let bounds: [String: Double]
    var sampler: Sampler
    var tools: [StressToolResult]
    /// A run in which no scenario finished has not passed.
    var passed: Bool { !tools.isEmpty && tools.allSatisfy(\.passed) }
    var failures: [String] {
        tools.flatMap { tool in tool.checks.filter { !$0.holds }.map { "\(tool.tool): \($0.name): \($0.detail)" } }
    }
    var advisories: [String] {
        tools.flatMap { tool in tool.checks.filter { !$0.passed && $0.advisory == true }.map { "\(tool.tool): \($0.name): \($0.detail)" } }
    }

    enum CodingKeys: String, CodingKey {
        case schema, runID, startedAt, finishedAt, device, hostBundleID, hostIsSeparate, macSync, library, bounds, sampler,
             tools, passed, failures
    }

    init(runID: String, startedAt: Date, device: Device, macSync: String, sampler: Sampler) {
        self.runID = runID; self.startedAt = startedAt; finishedAt = startedAt; self.device = device
        hostBundleID = StressGate.hostBundleID; hostIsSeparate = StressGate.hostIsSeparate
        self.macSync = macSync
        library = "a temporary library made for each scenario and removed after it; the app's own library is never opened"
        bounds = StressBounds.summary; self.sampler = sampler; tools = []
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schema, forKey: .schema); try c.encode(runID, forKey: .runID)
        try c.encode(startedAt, forKey: .startedAt); try c.encode(finishedAt, forKey: .finishedAt)
        try c.encode(device, forKey: .device); try c.encode(hostBundleID, forKey: .hostBundleID)
        try c.encode(hostIsSeparate, forKey: .hostIsSeparate); try c.encode(macSync, forKey: .macSync)
        try c.encode(library, forKey: .library); try c.encode(bounds, forKey: .bounds)
        try c.encode(sampler, forKey: .sampler); try c.encode(tools, forKey: .tools)
        try c.encode(passed, forKey: .passed); try c.encode(failures, forKey: .failures)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        runID = try c.decode(String.self, forKey: .runID); startedAt = try c.decode(Date.self, forKey: .startedAt)
        finishedAt = try c.decode(Date.self, forKey: .finishedAt); device = try c.decode(Device.self, forKey: .device)
        hostBundleID = try c.decode(String.self, forKey: .hostBundleID)
        hostIsSeparate = try c.decode(Bool.self, forKey: .hostIsSeparate)
        macSync = try c.decode(String.self, forKey: .macSync); library = try c.decode(String.self, forKey: .library)
        bounds = try c.decode([String: Double].self, forKey: .bounds); sampler = try c.decode(Sampler.self, forKey: .sampler)
        tools = try c.decode([StressToolResult].self, forKey: .tools)
    }
}

/// The run's summary, kept across the test methods and written after each one, so a run cut short still leaves one.
@MainActor
enum StressRun {
    static let runID: String = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd-HHmmss"
        return format.string(from: Date())
    }()

    /// Files land here on the device (the test's own temporary folder) and come back in the xcresult.
    static let directory: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("EmberPadStress/\(runID)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    /// Set by the sampler's self-check: whether the frame sampler can read what PencilKit draws here.
    static var samplerWorks = true
    static var samplerSelfCheck = "not run"

    /// The size of PencilKit's own record of the drawings this app has made (kept in the app's standard defaults). It
    /// grows with every drawing, survives relaunches, and PencilKit rewrites all of it while the main thread waits in
    /// `PKDrawing(strokes:)`, so a large one stalls the page. The script removes the stress app first, so each run starts
    /// from an empty record.
    static var pencilKitReplicaBytes: Int { UserDefaults.standard.data(forKey: "com.apple.PencilKit.replicas")?.count ?? 0 }
    static var rowsTopDown = true

    static var summary: StressSummary = {
        let screen = UIScreen.main
        var system = utsname()
        uname(&system)
        let machine = withUnsafeBytes(of: &system.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? machine
        let device = StressSummary.Device(model: model, name: UIDevice.current.model,
                                          system: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
                                          simulator: StressGate.isSimulator, screenScale: Double(screen.scale),
                                          maximumFramesPerSecond: screen.maximumFramesPerSecond,
                                          screenPoints: [Double(screen.bounds.width), Double(screen.bounds.height)])
        let macSync: String
        do {
            macSync = try PairingKeychain().load() == nil
                ? "off: this test app's own Keychain holds no pairing, so it never connects to a Mac"
                : "PAIRED: this host holds a pairing credential"
        } catch {
            macSync = "off: this host cannot read a pairing from the Keychain (\(error)), so it never connects to a Mac"
        }
        return StressSummary(runID: runID, startedAt: Date(), device: device, macSync: macSync,
                             sampler: .init(mode: "iosurface", selfCheck: samplerSelfCheck, rowsTopDown: rowsTopDown))
    }()

    static func record(_ result: StressToolResult) {
        summary.tools.removeAll { $0.tool == result.tool }
        summary.tools.append(result)
        summary.finishedAt = Date()
        summary.sampler = .init(mode: "iosurface", selfCheck: samplerSelfCheck, rowsTopDown: rowsTopDown)
        try? write()
    }

    /// Attaches the summary to `testCase`, for the scripts to copy out of the result bundle.
    static func attach(to testCase: XCTestCase) throws {
        try write()
        let json = XCTAttachment(data: try summaryJSON(), uniformTypeIdentifier: "public.json")
        json.name = "stress-summary.json"
        json.lifetime = .keepAlways
        testCase.add(json)
        let markdown = XCTAttachment(string: markdown())
        markdown.name = "stress-summary.md"
        markdown.lifetime = .keepAlways
        testCase.add(markdown)
    }

    static func summaryJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(summary)
    }

    static func write() throws {
        try summaryJSON().write(to: directory.appendingPathComponent("summary.json"), options: .atomic)
        try Data(markdown().utf8).write(to: directory.appendingPathComponent("summary.md"), options: .atomic)
        if let output = ProcessInfo.processInfo.environment[StressGate.outputKey], !output.isEmpty, StressGate.isSimulator {
            let target = URL(fileURLWithPath: output, isDirectory: true)
            try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            for file in files {
                let destination = target.appendingPathComponent(file.lastPathComponent)
                try? FileManager.default.removeItem(at: destination)
                try? FileManager.default.copyItem(at: file, to: destination)
            }
        }
    }

    static func markdown() -> String {
        let s = summary
        var lines = ["# EmberPad device drawing stress test", "",
                     "Run \(s.runID) on \(s.device.model) (\(s.device.system)\(s.device.simulator ? ", Simulator" : "")), "
                        + "\(s.device.maximumFramesPerSecond) Hz, host `\(s.hostBundleID)`.",
                     "Mac sync: \(s.macSync).", "Library: \(s.library).",
                     "Frame sampler: \(s.sampler.mode), self-check \(s.sampler.selfCheck).", "",
                     "Result: **\(s.passed ? "PASS" : "FAIL")**, \(s.tools.filter(\.passed).count) of \(s.tools.count) tools pass.", "",
                     "| Tool | Result | Pen to ink p95 / max (ms) | Longest frame gap (ms) | Hidden frames | Failed checks |",
                     "| --- | --- | --- | --- | --- | --- |"]
        func ms(_ key: String, _ metrics: [String: Double]) -> String { metrics[key].map { String(format: "%.0f", $0) } ?? "-" }
        for tool in s.tools {
            let failed = tool.checks.filter { !$0.holds }.map(\.name).joined(separator: "; ")
            lines.append("| \(tool.tool) | \(tool.passed ? "pass" : "FAIL") | \(ms("penToInkP95Ms", tool.metrics)) / "
                         + "\(ms("penToInkMaxMs", tool.metrics)) | \(ms("longestFrameGapMs", tool.metrics)) | "
                         + "\(tool.hiddenRuns.reduce(0) { $0 + $1.frames }) | \(failed.isEmpty ? "-" : failed) |")
        }
        lines += ["", "Bounds: pen to ink p95 \(Int(StressBounds.penToInkP95 * 1000)) ms and max "
                  + "\(Int(StressBounds.penToInkMax * 1000)) ms; longest frame gap \(Int(StressBounds.longestFrameGap * 1000)) ms; "
                  + "removal \(Int(StressBounds.removal * 1000)) ms; landing \(Int(StressBounds.landing * 1000)) ms.", ""]
        let engine = s.tools.filter { $0.readings != nil }
        if !engine.isEmpty {
            lines += ["## Ink engine spike (EP223)", "", "| Scenario | Reading | Measured | Pass mark | Result |", "| --- | --- | --- | --- | --- |"]
            for tool in engine {
                for reading in tool.readings ?? [] {
                    lines.append("| \(tool.tool) | \(reading.name) | \(reading.value) | \(reading.passMark) | "
                                 + "\(reading.passed.map { $0 ? "pass" : "MISS" } ?? "-") |")
                }
            }
            lines.append("")
            for tool in engine { lines += tool.notes.map { "- \(tool.tool): \($0)" } }
            lines.append("")
        }
        let failures = s.failures
        if !failures.isEmpty {
            lines += ["## Failures", ""] + failures.map { "- \($0)" } + [""]
        }
        if !s.advisories.isEmpty {
            lines += ["## Reported, not failed on", ""] + s.advisories.map { "- \($0)" } + [""]
        }
        for tool in s.tools where !tool.hiddenRuns.isEmpty {
            lines += ["## Ink off the screen: \(tool.tool)", ""]
            for run in tool.hiddenRuns.prefix(12) {
                lines.append(String(format: "- %@ at %.2f s for %.0f ms (%d frames, up to %.0f%% of it): %@%@", run.mark, run.start,
                                    run.durationMs, run.frames, run.worstHiddenFraction * 100, run.model,
                                    run.evidence.map { " Evidence: \($0)." } ?? ""))
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - The page

/// A worksheet on screen as the editor shows it: the page renderer filling the window, with the floating tool palette
/// over it, on a synthetic three-page worksheet in a temporary library.
@MainActor
final class StressPage {
    let controller: PDFOverlayPageController
    let session: DocumentSession
    let tools: ToolState
    let window: UIWindow
    let sampler: StressFrameSampler
    private let root: URL
    private let suiteName: String
    private let palette: UIHostingController<StressPalette>
    /// The class view, when the run has one (`StressGate.classView`).
    private(set) var classWindow: UIWindow?

    /// Pages made by earlier scenarios, held weakly: any still alive when a scenario starts is reported, since a page
    /// left running slows every scenario after it.
    private static var earlier: [WeakController] = []
    private struct WeakController { weak var controller: PDFOverlayPageController? }
    static var earlierStillAlive: Int { earlier.filter { $0.controller != nil }.count }

    /// `presenting` has the student view show the worksheet from the start, as once a teacher has opened it in class
    /// with the student view not paused (EP148: the Present latency run); the stress scenarios leave it paused, unless
    /// the run has the class view showing (EP228).
    convenience init(pages: Int = 3, ink: [Int: [PKStroke]] = [:], presenting: Bool = false) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ep110-\(UUID().uuidString)", isDirectory: true)
        let session = try StudentMirrorFixture.session(.student, pages: pages, root: root)
        for (page, strokes) in ink { session.update(PKDrawing(strokes: strokes), page: page) }
        try self.init(session: session, root: root, presenting: presenting)
    }

    /// A page showing `session`, whose library is in `root`; `close` removes `root`.
    init(session: DocumentSession, root: URL, presenting: Bool = false) throws {
        self.session = session
        self.root = root
        suiteName = "EmberPadTests.EP110.\(UUID().uuidString)"
        tools = ToolState(defaults: UserDefaults(suiteName: suiteName)!)
        tools.select(.pen)
        let student = StudentDisplayModel()
        if presenting || StressGate.classView {
            // Before the renderer publishes its first page, as the app does it.
            student.opened(session.record)
            student.paused = false
        }
        controller = PDFOverlayPageController(session: session, student: student, tools: tools)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication })
        window = UIWindow(windowScene: scene)
        window.frame = StressGate.windowFrame(in: scene.coordinateSpace.bounds)
        let container = UIViewController()
        container.view.backgroundColor = .emberCanvas
        container.addChild(controller)
        controller.view.frame = container.view.bounds
        controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.view.addSubview(controller.view)
        controller.didMove(toParent: container)
        palette = UIHostingController(rootView: StressPalette(tools: tools))
        palette.view.backgroundColor = .clear
        palette.view.isUserInteractionEnabled = false
        container.addChild(palette)
        palette.view.frame = container.view.bounds
        palette.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.view.addSubview(palette.view)
        palette.didMove(toParent: container)
        window.rootViewController = container
        window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 1)
        window.makeKeyAndVisible()
        if StressGate.classView {
            // Under the page's window, where it lays out and draws its pictures as on the projector and takes no touches.
            let projector = UIWindow(windowScene: scene)
            projector.frame = CGRect(origin: .zero, size: StressGate.projector)
            projector.traitOverrides.displayScale = 1
            projector.rootViewController = UIHostingController(rootView: StudentDisplayView(model: student))
            projector.windowLevel = .normal
            projector.isUserInteractionEnabled = false
            projector.isHidden = false
            classWindow = projector
        }
        sampler = StressFrameSampler()
        let deadline = Date().addingTimeInterval(5)
        while controller.canvases[0]?.window == nil, Date() < deadline { Self.pump(0.05) }
        Self.pump(0.4)
        // The ink already on the page is the page's, with no undo step.
        canvas(0)?.undoManager?.removeAllActions()
        sampler.page = self
        sampler.start()
    }

    func close() {
        sampler.stop()
        Self.earlier.append(WeakController(controller: controller))
        window.isHidden = true
        window.rootViewController = nil
        classWindow?.isHidden = true
        classWindow?.rootViewController = nil
        classWindow = nil
        try? FileManager.default.removeItem(at: root)
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
    }

    func canvas(_ page: Int) -> PKCanvasView? { controller.canvases[page] }
    func inkView(_ page: Int) -> PageInkView? { canvas(page)?.superview as? PageInkView }
    func saved(_ page: Int) -> [PKStroke] { StressHarnessTime.measure { session.drawing(on: page).strokes } }
    func shown(_ page: Int) -> [PKStroke] { canvas(page)?.drawing.strokes ?? [] }

    /// Runs the main run loop for `seconds`, as the app's own time passes between Pencil samples.
    static func pump(_ seconds: TimeInterval) {
        let end = CACurrentMediaTime() + seconds
        repeat {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: min(max(end - CACurrentMediaTime(), 0), 0.002)))
        } while CACurrentMediaTime() < end
    }

    /// Waits until nothing is left to land: PencilKit's commits, the pen's swaps, a stroke put back, a pending erase.
    func settle(timeout: TimeInterval = 8) {
        let deadline = Date().addingTimeInterval(timeout)
        Self.pump(0.1)
        while controller.hasPendingInk || !controller.inkFlights.isEmpty || !controller.livePen.strokes.allSatisfy(\.isLifted)
                || controller.livePen.strokes.contains(where: \.owed) || controller.wholeStrokeErase != nil
                || controller.highlighterErasePending, Date() < deadline {
            Self.pump(0.02)
        }
        Self.pump(0.25)
    }

    /// The recognisers a Pencil touch on `canvas` reaches, as UIKit would hand them the touch: every enabled one on
    /// the canvas and its superviews that takes the Pencil and whose delegate accepts this touch. Only EmberPad's own
    /// recognisers and PencilKit's drawing recogniser are fed; UIKit's scroll and zoom recognisers never see the
    /// stand-in touch, so the page never scrolls under the Pencil.
    func recognizers(for touch: PencilTouchStub, on canvas: PKCanvasView) -> [UIGestureRecognizer] {
        let appBundle = Bundle(for: PDFOverlayPageController.self)
        var chain: [UIView] = []
        var view: UIView? = canvas.pencilCanvas
        while let current = view { chain.append(current); view = current.superview }
        let pencil = NSNumber(value: UITouch.TouchType.pencil.rawValue)
        var found: [UIGestureRecognizer] = []
        // PencilKit's own drawing recogniser is not in the canvas's list; it goes first, as UIKit hands it the touch
        // first. Its delegate is asked, as UIKit asks it, and decides nothing here (as in `PencilStroke`).
        let drawing = canvas.pencilCanvas.drawingGestureRecognizer
        if drawing.isEnabled {
            _ = drawing.delegate?.gestureRecognizer?(drawing, shouldReceive: touch)
            found.append(drawing)
        }
        for view in chain {
            for recognizer in view.gestureRecognizers ?? [] {
                guard recognizer !== drawing, recognizer.isEnabled, !(recognizer is UIHoverGestureRecognizer),
                      Bundle(for: type(of: recognizer)) == appBundle,
                      recognizer.allowedTouchTypes.contains(pencil) else { continue }
                if let delegate = recognizer.delegate, delegate.gestureRecognizer?(recognizer, shouldReceive: touch) == false { continue }
                found.append(recognizer)
            }
        }
        return found
    }
}

/// The floating tool palette as the editor places it, following the tools' dock and place (EP100, EP101).
struct StressPalette: View {
    let tools: ToolState

    var body: some View {
        ToolbarFloatLayout(dock: tools.settings.toolbarDock, along: tools.settings.toolbarAlong) {
            ToolbarStrip(tools: tools, dock: tools.settings.toolbarDock)
        }
    }
}

// MARK: - The Pencil

/// One stand-in Apple Pencil touch, sampled at 240 Hz in real time and delivered in events of two samples, as an
/// Apple Pencil's are at 120 Hz. Points are in page points.
@MainActor
struct StressPencil {
    static let sampleRate: Double = 240
    let page: StressPage
    let pageIndex: Int
    private(set) var touch: PencilTouchStub?
    private var recognizers: [UIGestureRecognizer] = []
    private var next: CFTimeInterval = 0
    private var samples = 0
    /// How long the last pen-down took on the main thread (EP143): focusing the page, finding the recognisers the
    /// touch reaches (their delegates are asked, as UIKit asks them) and their `touchesBegan`. All of it is charged to
    /// the app in the frame gap it falls in; this only says how much of such a gap the pen-down was.
    private(set) var downTook: CFTimeInterval = 0

    init(page: StressPage, pageIndex: Int) { self.page = page; self.pageIndex = pageIndex }

    private var canvas: PKCanvasView? { page.canvas(pageIndex) }

    mutating func down(at point: CGPoint) {
        guard let canvas, let window = canvas.window else { return }
        let began = CACurrentMediaTime()
        // A touch on a page focuses that page first, as `PageHitTestPDFView.hitTest` does for a real touch.
        let pdfView = page.controller.pdfView
        pdfView.focusCanvas(at: canvas.pageSpace.convert(point, to: pdfView))
        let touch = PencilTouchStub(window: window, view: canvas, at: canvas.pageSpace.convert(point, to: nil))
        self.touch = touch
        recognizers = page.recognizers(for: touch, on: canvas)
        recognizers.forEach { $0.touchesBegan([touch], with: PencilEventStub(touch)) }
        next = CACurrentMediaTime()
        downTook = next - began
        samples = 0
        pace()
    }

    /// One Pencil sample at `point`.
    mutating func move(to point: CGPoint) {
        guard let canvas, let touch else { return }
        touch.point = canvas.pageSpace.convert(point, to: nil)
        touch.time = ProcessInfo.processInfo.systemUptime
        touch.stubPhase = .moved
        let event = PencilEventStub(touch)
        recognizers.forEach { $0.touchesMoved([touch], with: event) }
        pace()
    }

    /// Keeps the Pencil still, as a hand holding it does, still sampling within a fraction of a point.
    mutating func hold(_ seconds: TimeInterval) {
        guard let canvas, let touch else { return }
        let still = canvas.pageSpace.convert(touch.point, from: nil)
        let end = CACurrentMediaTime() + seconds
        var k = 0
        while CACurrentMediaTime() < end {
            k += 1
            move(to: CGPoint(x: still.x + 0.3 * sin(CGFloat(k)), y: still.y + 0.3 * cos(CGFloat(k))))
        }
    }

    mutating func lift(cancelled: Bool = false) {
        guard let touch else { return }
        touch.time = ProcessInfo.processInfo.systemUptime
        touch.stubPhase = cancelled ? .cancelled : .ended
        let event = PencilEventStub(touch)
        if cancelled { recognizers.forEach { $0.touchesCancelled([touch], with: event) } }
        else { recognizers.forEach { $0.touchesEnded([touch], with: event) } }
        page.sampler.pencilLifted()
        self.touch = nil
        recognizers = []
        // The lift's own event; the next pen-down may follow at once.
        RunLoop.main.run(mode: .default, before: Date())
    }

    /// Lets the run loop turn until the next sample is due: every second sample, so the app sees 120 events a second.
    private mutating func pace() {
        samples += 1
        next += 1 / Self.sampleRate
        guard samples % 2 == 0 else { return }
        RunLoop.main.run(mode: .default, before: Date())
        while CACurrentMediaTime() < next {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: max(0, min(next - CACurrentMediaTime(), 0.002))))
        }
        // Fallen behind (a stall): the samples a real Pencil sent meanwhile arrive together, so catch up.
        if CACurrentMediaTime() - next > 0.05 { next = CACurrentMediaTime() }
    }
}

// MARK: - Shapes of writing

enum StressInk {
    /// The Pencil's samples along `points`, at `speed` page points a second, as a moving hand draws them.
    ///
    /// Working them out keeps the main thread for a while (EP143: tens of milliseconds for a lasso's loop on the
    /// iPad), and no frame is drawn meanwhile. Before a part of a scenario that is timed by its frame gaps, work them
    /// out ahead of the pause that comes before it, not between that pause and the part.
    static func samples(_ points: [CGPoint], speed: CGFloat, seed: UInt64) -> [CGPoint] {
        ScribbleFixtures.pencil(points, speed: speed, rounding: 1, tremor: 0.25, seed: seed)
    }

    /// A "(" bracket about 36 pt tall with its top left at `origin`, as the class's bracket that vanished.
    static func bracket(at origin: CGPoint) -> [CGPoint] {
        (0...10).map { k in
            let angle = CGFloat.pi * (0.65 + 0.7 * CGFloat(k) / 10)
            return CGPoint(x: origin.x + 14 + 14 * cos(angle), y: origin.y + 18 - 18 * sin(angle))
        }
    }

    /// A short handwritten-looking curve of `width` starting at `origin`.
    static func squiggle(at origin: CGPoint, width: CGFloat = 26, seed: Int = 0) -> [CGPoint] {
        (0...24).map { k in
            let t = CGFloat(k) / 24
            return CGPoint(x: origin.x + width * t, y: origin.y + 8 * sin(t * 9 + CGFloat(seed)))
        }
    }

    static func line(from a: CGPoint, to b: CGPoint, steps: Int = 40) -> [CGPoint] {
        (0...steps).map { k in
            let t = CGFloat(k) / CGFloat(steps)
            return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t + 1.2 * sin(t * 11))
        }
    }

    /// Fountain-pen strokes already on the page before a scenario begins: two lines of handwriting near the top.
    static func bystanders(top: CGFloat = 96) -> [PKStroke] {
        let lines = ScribbleFixtures.handwriting("words here", at: CGPoint(x: 60, y: top))
            + ScribbleFixtures.handwriting("hold still", at: CGPoint(x: 330, y: top))
        return lines.enumerated().map { n, points in
            let control = points.enumerated().map { k, p in
                PKStrokePoint(location: p, timeOffset: Double(k) / 240, size: CGSize(width: 2.5, height: 2.5), opacity: 1,
                              force: 1, azimuth: 0, altitude: .pi / 2)
            }
            return PKStroke(ink: PKInk(.fountainPen, color: .black),
                            path: PKStrokePath(controlPoints: control, creationDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(n))))
        }
    }

    /// Points along a stroke as it is drawn now (its path through its transform), at most `count` of them, leaving out
    /// its tips, where the ink is thinnest.
    static func points(of stroke: PKStroke, count: Int = 8) -> [CGPoint] {
        StressHarnessTime.measure { pointsWithoutTiming(of: stroke, count: count) }
    }

    private static func pointsWithoutTiming(of stroke: PKStroke, count: Int) -> [CGPoint] {
        let path = stroke.path.interpolatedPoints(by: .distance(3)).map { $0.location.applying(stroke.transform) }
        guard path.count > 4 else { return path }
        let inner = Array(path.dropFirst(path.count / 10).dropLast(path.count / 10))
        let step = max(1, inner.count / count)
        return stride(from: 0, to: inner.count, by: step).map { inner[$0] }
    }

    static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

    /// Points along a stroke that still show ink: a partial erase leaves the path whole and masks the part it took.
    static func inkedPoints(of stroke: PKStroke, spacing: CGFloat = 1) -> [CGPoint] {
        StressHarnessTime.measure {
            stroke.path.interpolatedPoints(by: .distance(spacing)).map(\.location)
                .filter { stroke.mask?.contains($0) ?? true }
                .map { $0.applying(stroke.transform) }
        }
    }
}

// MARK: - The frame sampler

/// Reads, on every display frame, whether ink is drawn at each tracked point: what PencilKit has rendered into the
/// IOSurfaces of the page canvas's tiles and of the live pen's layers (unless hidden, or masked off there). It also
/// times each display frame, for the main thread's stalls.
@MainActor
final class StressFrameSampler {
    final class Mark {
        let id: Int
        let label: String
        let page: Int
        let points: [CGPoint]
        /// When the Pencil passed each point, for pen-to-ink latency; nil for ink that was already there.
        var drawnAt: [CFTimeInterval?]
        var firstSeen: [CFTimeInterval?]
        var liftedAt: CFTimeInterval?
        /// The first frame after the lift with nearly all of it drawn. From then on it must stay drawn.
        var landedAt: CFTimeInterval?
        /// The first frame after the lift on which the page's own tiles draw nearly all of it: the live pen (if any)
        /// has handed it over.
        var pageDrawnAt: CFTimeInterval?
        /// Whether its points' pen-to-ink times count (the pen's live ink; PencilKit's own wet ink cannot be read).
        var timesInk = false
        enum Expect { case visible, gone(since: CFTimeInterval), released }
        var expect: Expect = .visible
        /// Ink meant to go, as the screen shows it (EP237): read once the GPU has finished its tiles, and not where a
        /// patch of the erase stands over the page. The removal checks judge this one.
        var leaving = Leaving()
        /// The same from the reading that waits for nothing and does not see the patches, as before EP237. Reported
        /// beside `leaving`, never judged.
        var earlierLeaving = Leaving()
        /// The first frame a patch of the erase stood over any of it, and the first after that on which none did.
        var patchUpAt: CFTimeInterval?
        var patchDownAt: CFTimeInterval?
        /// The frames on which what is read of it changed, once it is meant to go (`ms` since the scenario began).
        var steps: [StressRemovalStep] = []
        /// Whether at least half of it has shown on some frame: ink never shown cannot be seen to leave.
        var everShown = false
        /// Read by the reading `leaving` is judged on from its writing, not only once it is meant to go.
        var followed = false
        /// When the sweep that removes it began.
        var leavesAt: CFTimeInterval?
        /// Whether any point of it was on the screen on some frame once due, so it could be read at all. Ink written
        /// where the screen does not show it is never judged (EP122).
        var everOnScreen = false
        /// The points the screen did not show on some frame after the Pencil passed them, before any frame read them as
        /// ink: their pen-to-ink times include that wait (EP132).
        var dueOffScreen: Set<Int> = []
        /// The points the frame before took for drawn only because their page tile was new that frame (EP144), and
        /// when that frame was. A point read bare on the next frame has been gone since then.
        var newTilePoints: Set<Int> = []
        var newTileAt: CFTimeInterval?
        var run: (start: CFTimeInterval, frames: Int, worst: Double, model: String, evidence: String?, screen: [Double]?)?

        init(id: Int, label: String, page: Int, points: [CGPoint], drawnAt: [CFTimeInterval?]) {
            self.id = id; self.label = label; self.page = page; self.points = points; self.drawnAt = drawnAt
            firstSeen = Array(repeating: nil, count: points.count)
        }
    }

    /// When ink meant to go went, by one way of reading it.
    struct Leaving {
        /// Whether at least half of it has shown on some frame, by any reading: ink never shown cannot be seen to leave.
        var everShown = false
        /// Whether this reading itself has seen that. Only then is its showing a return; before, it is its landing. The
        /// earlier reading's word for it made a highlight that had not landed yet read as one that blinked.
        var seen = false
        /// The first frame this reading saw it.
        var firstShownAt: CFTimeInterval?
        /// The first frame it was away, whatever came after.
        var firstGoneAt: CFTimeInterval?
        /// The frame it went for good.
        var goneAt: CFTimeInterval?
        /// Its first return after going.
        var cameBackAt: CFTimeInterval?

        mutating func read(shown: Int, of judged: Int, at now: CFTimeInterval) {
            if Double(shown) <= 0.1 * Double(judged) {
                if goneAt == nil, everShown { goneAt = now }
                if firstGoneAt == nil { firstGoneAt = goneAt }
            } else if Double(shown) >= 0.5 * Double(judged) {
                if goneAt != nil {
                    // Ink that went and came back has not been removed yet: the removal is timed from when it goes for
                    // good, and the first return is kept as the flicker.
                    if seen { if cameBackAt == nil { cameBackAt = now } } else { firstGoneAt = nil }
                    goneAt = nil
                }
                if firstShownAt == nil { firstShownAt = now }
                everShown = true
                seen = true
            }
        }
    }

    weak var page: StressPage?
    /// Called at the start of every display frame, before anything is read: the self-check forces what a frame shows here.
    var beforeRead: (() -> Void)?
    private(set) var marks: [Int: Mark] = [:]
    private var nextID = 0
    private var link: CADisplayLink?
    private var lastFrame: CFTimeInterval?
    private(set) var frameGaps: [Double] = []
    private(set) var costs: [Double] = []
    private(set) var hiddenRuns: [StressHiddenRun] = []
    private(set) var evidence: [String] = []
    private(set) var frames = 0
    var scenarioStart = CACurrentMediaTime()
    var scenario = "scenario"
    /// Points off the screen are not judged (the page scrolled them away), counted here.
    private(set) var offScreenSamples = 0
    /// Outline flicker for scribble to erase: frames on which the outline went away and came back during a scribble.
    var watchScribbleOutline = false
    private(set) var scribbleOutlineShown = false
    private(set) var scribbleOutlineFlickers = 0
    private var scribbleOutlineHiddenSince: CFTimeInterval?
    private(set) var scribbleOutlineFirstShown: CFTimeInterval?
    /// When the Pencil lifted, every time in the scenario, any tool: the landing clock starts at the last one
    /// before the page drew a stroke (`StressBounds.landing`).
    private(set) var pencilLifts: [CFTimeInterval] = []

    func pencilLifted(at time: CFTimeInterval = CACurrentMediaTime()) { pencilLifts.append(time) }

    /// When the pause in the writing that let `mark` land began: the last Pencil lift up to the frame the page drew
    /// it, never before its own lift.
    func pauseStart(landing mark: Mark) -> CFTimeInterval? {
        guard let lift = mark.liftedAt, let drawn = mark.pageDrawnAt else { return nil }
        return max(lift, pencilLifts.last { $0 <= drawn } ?? lift)
    }

    func start() {
        guard link == nil else { return }
        let link = CADisplayLink(target: StressFrameTarget(self), selector: #selector(StressFrameTarget.frame(_:)))
        let fastest = Float(UIScreen.main.maximumFramesPerSecond)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: fastest, preferred: fastest)
        link.add(to: .main, forMode: .common)
        self.link = link
        // After the app's own last look at the tiles (`HandoverWatch`, 1,999,000), before Core Animation's commit (2,000,000).
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 1_999_500) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.readFollowed() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        commitObserver = observer
    }

    func stop() {
        finishRuns(at: CACurrentMediaTime())
        link?.invalidate()
        link = nil
        if let commitObserver { CFRunLoopObserverInvalidate(commitObserver) }
        commitObserver = nil
    }

    private var commitObserver: CFRunLoopObserver?
    /// The followed marks to read before this frame goes to the screen, and what the earlier reading took them for.
    private var followed: [(mark: Mark, earlier: [Int: Bool])] = []

    /// Reads the followed marks as the frame goes to the screen. At the frame's start, PencilKit may have changed a tile
    /// the app has not looked at yet: ink read as drawn twice or not at all there never reached the screen (EP237).
    private func readFollowed() {
        guard !followed.isEmpty, let page else { return }
        let waiting = followed
        followed = []
        StressHarnessTime.measure {
            finishedBudget = Self.syncReadsPerFrame
            defer { unlockAll() }
            var pages: [Int: PageFrame] = [:]
            for (mark, earlier) in waiting {
                let shown = pages[mark.page] ?? pageFrame(mark.page, in: page)
                pages[mark.page] = shown
                judgeLeaving(mark, earlier: earlier, tiles: shown, at: CACurrentMediaTime())
            }
        }
    }

    /// Starts timing frames afresh (each scenario's own stalls).
    func resetTiming() {
        frameGaps = []; appFrameGaps = []; appFrameTimes = []; costs = []; lastFrame = nil; metalFrames = 0
    }

    /// Every stall longer than `limit` so far, the sampler's own work taken off as in `appFrameGaps`: the frame before it
    /// and the frame that ended it.
    func stalls(over limit: Double) -> [(from: CFTimeInterval, to: CFTimeInterval)] {
        zip(zip(frameGaps, appFrameGaps), appFrameTimes).filter { $0.0.1 > limit }.map { ($0.1 - $0.0.0, $0.1) }
    }

    /// The app's own frame gaps while `body` runs (EP126): each gap a frame ends inside it, and when it ended.
    ///
    /// A gap is counted where it ends, so the first gap of a part began before the part did and holds whatever the
    /// main thread did since that frame (EP143). The test's own work on the main thread (reading the page's ink,
    /// working out a Pencil's samples) must therefore come before the pause that precedes a timed part, never between
    /// that pause and the part: there it is taken for the app stalling. `StressPhase.lead` says how long before the
    /// part its first gap began, so a stall reported in a part's first gap can be told from one the part caused.
    func gaps(during body: () -> Void) -> StressPhase {
        let start = appFrameGaps.count
        let lead = lastFrame.map { CACurrentMediaTime() - $0 } ?? 0
        body()
        return StressPhase(gaps: Array(appFrameGaps.dropFirst(start)), ends: Array(appFrameTimes.dropFirst(start)), lead: lead)
    }

    @discardableResult
    func add(_ label: String, page: Int, points: [CGPoint], drawnAt: [CFTimeInterval?]? = nil, lifted: Bool = false,
             timesInk: Bool = false) -> Int {
        nextID += 1
        let mark = Mark(id: nextID, label: label, page: page, points: points,
                        drawnAt: drawnAt ?? Array(repeating: nil, count: points.count))
        mark.timesInk = timesInk
        if lifted { mark.liftedAt = CACurrentMediaTime() }
        marks[nextID] = mark
        return nextID
    }

    func drawn(_ id: Int, point index: Int, at time: CFTimeInterval) { marks[id]?.drawnAt[index] = time }
    func mark(_ id: Int) -> Mark? { marks[id] }
    var allMarks: [Mark] { marks.values.sorted { $0.id < $1.id } }
    func lifted(_ id: Int) { marks[id]?.liftedAt = CACurrentMediaTime() }

    /// The test removes this ink on purpose: from `since` it should leave the screen, and not come back.
    func expectGone(_ id: Int, since: CFTimeInterval = CACurrentMediaTime()) {
        guard let mark = marks[id] else { return }
        close(mark, at: since)
        if case .gone = mark.expect {} else {
            // What the earlier reading saw before is enough to ask that the ink goes, never that it came back.
            mark.leaving.everShown = mark.leaving.everShown || mark.everShown
            if !mark.followed { mark.leaving.seen = showsNow(mark) }
            mark.earlierLeaving.everShown = mark.everShown
            mark.earlierLeaving.seen = mark.everShown
            mark.leavesAt = since
        }
        mark.expect = .gone(since: since)
    }

    /// `id` is judged from now on as ink meant to go is, on tiles the GPU has finished, and every change in it kept.
    func follow(_ id: Int) { marks[id]?.followed = true }

    /// Whether at least half of `mark` is on the screen now, on tiles the GPU has finished.
    private func showsNow(_ mark: Mark) -> Bool {
        guard let page else { return false }
        return StressHarnessTime.measure {
            finishedBudget = Self.syncReadsPerFrame
            defer { unlockAll() }
            let tiles = pageFrame(mark.page, in: page)
            let points = mark.points.filter { tiles.visible.contains($0) }
            return !points.isEmpty && points.filter { isOnScreen($0, tiles: tiles) == true }.count * 2 >= points.count
        }
    }

    /// Whether a tile of the page and one of a canvas above it both show ink at `point`, on tiles the GPU has finished.
    private func isDrawnTwice(_ point: CGPoint, tiles shown: PageFrame) -> Bool {
        var page = false, above = false
        for n in shown.candidates(point) {
            let tile = shown.tiles[n]
            guard tile.frame.contains(point), (finishedAlpha(at: point, in: tile) ?? 0) > 24 else { continue }
            if let live = tile.live {
                if !shown.isMasked(point, on: live) { above = true }
            } else if !shown.isPatched(point, on: tile) {
                page = true
            }
        }
        return page && above
    }

    /// How strong the ink at `point` is on the page's own tiles, how many of them lie over it, and how strong it is on the
    /// canvases above the page, on tiles the GPU has finished (EP236).
    private func strength(at point: CGPoint, tiles shown: PageFrame) -> (page: Int, over: Int, copy: Int) {
        var page = 0, over = 0, copy = 0
        for n in shown.candidates(point) {
            let tile = shown.tiles[n]
            guard tile.frame.contains(point) else { continue }
            let alpha = Int(finishedAlpha(at: point, in: tile) ?? 0)
            if let live = tile.live {
                if !shown.isMasked(point, on: live) { copy = max(copy, alpha) }
            } else {
                over += 1
                if !shown.isPatched(point, on: tile) { page = max(page, alpha) }
            }
        }
        return (page, over, copy)
    }

    /// What the canvases ink is written on do at `points`: PencilKit can show ink there in its live Metal view, which
    /// cannot be read, so ink bare on the page is off the screen for certain only where no such view stands over it.
    private func copyState(at points: [CGPoint], tiles: PageFrame, page index: Int) -> String {
        guard let inkView = page?.inkView(index) else { return "no page" }
        let copies = (inkView.leavingCaptures + [inkView.capture].compactMap { $0 }).filter { !$0.drawing.strokes.isEmpty }
        guard !copies.isEmpty else { return "no copy" }
        return copies.map { copy in
            if !Self.shows(copy, upTo: inkView.canvas) { return "hidden" }
            let masked = points.filter { Self.isMasked($0, on: copy) }.count
            if masked == points.count { return "masked" }
            let live = copy.subviews.contains {
                NSStringFromClass(type(of: $0)).contains("TiledCanvasView") && !$0.isHidden && $0.alpha > 0.01
            }
            return (live ? "live Metal view" : "bare") + (masked > 0 ? ", masked at \(masked) of \(points.count)" : "")
        }.joined(separator: " + ")
    }

    /// No longer judged at all (moved, or left to the app's own choice).
    func release(_ id: Int) {
        guard let mark = marks[id] else { return }
        close(mark, at: CACurrentMediaTime())
        mark.expect = .released
    }

    func releaseAll() { marks.keys.forEach(release) }

    /// Where `points` of page `index` are on the screen now, in window points [x, y, width, height].
    func screenBox(_ points: [CGPoint], page index: Int) -> [Double]? {
        guard let canvas = page?.canvas(index), let window = canvas.window, !points.isEmpty else { return nil }
        let xs = points.map(\.x), ys = points.map(\.y)
        let box = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        let rect = canvas.pageSpace.convert(box, to: window)
        return [rect.minX, rect.minY, rect.width, rect.height].map { (Double($0) * 10).rounded() / 10 }
    }

    // MARK: Per frame

    fileprivate func frame(_ link: CADisplayLink) {
        if lastFrame == nil { _ = StressHarnessTime.take() }
        let now = CACurrentMediaTime()
        if let lastFrame {
            frameGaps.append(now - lastFrame)
            // The app's own share of the gap: the sampler's work on the frame before is taken off.
            // The test's own reading and checking between frames is not the app's either.
            let gap = max(0, now - lastFrame - lastCost - StressHarnessTime.take())
            if gap > (appFrameGaps.max() ?? 0) { longestGapAt = lastFrame - scenarioStart }
            appFrameGaps.append(gap)
            appFrameTimes.append(now)
        }
        lastFrame = now
        frames += 1
        beforeRead?()
        syncBudget = Self.syncReadsPerFrame
        finishedBudget = Self.syncReadsPerFrame
        // Surfaces come and go (an ObjectIdentifier can be reused), so the reads kept are dropped every second.
        if frames % 120 == 0 { alphaCache = [:] }
        sample(at: now)
        lastCost = CACurrentMediaTime() - now
        costs.append(lastCost)
    }

    /// Tiles read again after waiting for the GPU, at most this many a frame, so the sampler's own cost stays small.
    /// Each tile waits once a frame however many points are read on it.
    static let syncReadsPerFrame = 24
    private var syncBudget = 0
    /// The same for ink meant to go (EP237), counted apart so that it never uses up the reads of ink meant to stay.
    private var finishedBudget = 0
    /// The longest one frame waited for the GPU to finish the tiles of ink meant to go, in seconds.
    private(set) var longestFinishedWait: Double = 0
    private var finishedWait: Double = 0
    /// Times ink meant to go was not judged on a frame, its tiles past the frame's waits.
    private(set) var unreadLeaving = 0
    /// Set when a read that had to wait for the GPU could not be made this frame.
    private var unconfirmed = false
    private var lastCost: CFTimeInterval = 0
    /// Frame gaps with the sampler's own work taken off: the stalls the app itself causes.
    private(set) var appFrameGaps: [Double] = []
    /// When each of `appFrameGaps` ended (EP126), to say where in a scenario a stall fell.
    private(set) var appFrameTimes: [CFTimeInterval] = []
    /// When the longest of them began, in seconds since the scenario began.
    private(set) var longestGapAt: Double = 0
    /// Frames on which a page was drawn by PencilKit's Metal view (the Pencil is down on it), so its pixels could
    /// not be read and its canvas's drawing was taken for what it shows.
    private(set) var metalFrames = 0

    /// One tile of ink as the screen shows it, in page points.
    private struct Tile {
        let frame: CGRect
        let surface: IOSurface
        /// The live pen layer it belongs to, if any; the page canvas's own tiles have none.
        let live: PKCanvasView?
        /// For a page tile, the view PencilKit draws the page in whose mask the tile is under, if it wears one.
        let host: ObjectIdentifier?
    }

    /// The part of a layer its mask leaves showing.
    private struct ShapeMask {
        let path: CGPath
        /// From page points to the mask's own space.
        let transform: CGAffineTransform

        func hides(_ point: CGPoint) -> Bool { !path.contains(point.applying(transform), using: .evenOdd) }
    }

    /// What one page shows on this frame.
    private struct PageFrame {
        var tiles: [Tile]
        /// While the Pencil is down on a page, PencilKit hides the page's tiles and draws its whole drawing with Metal,
        /// which cannot be read back. The page's ink is then taken from the canvas's drawing: a stroke there, in ink
        /// that is not clear, is what Metal draws.
        var metal: Bool
        var model: [ModelStroke]
        /// The part of the page the screen shows, in page points.
        var visible: CGRect
        /// The page's own tiles whose surfaces the frame before did not have (EP144): PencilKit made them since, and
        /// has not drawn them yet if they read bare. Empty unless Metal draws the page and the frame before read it.
        var newSurfaces: Set<ObjectIdentifier> = []
        /// The tiles over each 64 pt square of the page, so a point is read against only those over it.
        var grid: [Int: [Int]] = [:]
        /// Whether each live layer's mask leaves a point showing, once per layer and frame.
        var masks: [ObjectIdentifier: (path: CGPath?, transform: CGAffineTransform, masked: Bool)] = [:]
        /// The holes an erase's patches cut in the views PencilKit draws the page in (EP237), and those of the view it
        /// draws with Metal while the Pencil is down. Read only for ink meant to go.
        var pageMasks: [ObjectIdentifier: ShapeMask] = [:]
        var metalMask: ShapeMask?

        static let cell: CGFloat = 64
        static func key(_ x: Int, _ y: Int) -> Int { (x + 1000) * 4096 + (y + 1000) }

        mutating func index() {
            for (n, tile) in tiles.enumerated() {
                let frame = tile.frame.insetBy(dx: -1, dy: -1)
                for x in Int(floor(frame.minX / Self.cell))...Int(floor(frame.maxX / Self.cell)) {
                    for y in Int(floor(frame.minY / Self.cell))...Int(floor(frame.maxY / Self.cell)) {
                        grid[Self.key(x, y), default: []].append(n)
                    }
                }
                if let live = tile.live, masks[ObjectIdentifier(live)] == nil {
                    if let mask = live.layer.mask as? CAShapeLayer, let inkView = live.superview?.superview {
                        // From page points to the mask's own space (the live layer's bounds origin at zero).
                        let bounds = live.layer.bounds
                        let origin = inkView.layer.convert(CGPoint.zero, to: live.layer)
                        let unitX = inkView.layer.convert(CGPoint(x: 1, y: 0), to: live.layer)
                        let unitY = inkView.layer.convert(CGPoint(x: 0, y: 1), to: live.layer)
                        let transform = CGAffineTransform(a: unitX.x - origin.x, b: unitX.y - origin.y, c: unitY.x - origin.x,
                                                          d: unitY.y - origin.y, tx: origin.x - bounds.minX, ty: origin.y - bounds.minY)
                        masks[ObjectIdentifier(live)] = (mask.path, transform, mask.path == nil)
                    } else {
                        masks[ObjectIdentifier(live)] = (nil, .identity, live.layer.mask != nil)
                    }
                }
            }
        }

        func candidates(_ point: CGPoint) -> [Int] {
            grid[Self.key(Int(floor(point.x / Self.cell)), Int(floor(point.y / Self.cell)))] ?? []
        }

        /// Whether a patch of the erase stands over `point`, so the page's own `tile` does not show there.
        func isPatched(_ point: CGPoint, on tile: Tile) -> Bool {
            tile.host.flatMap { pageMasks[$0] }?.hides(point) ?? false
        }

        func isMasked(_ point: CGPoint, on live: PKCanvasView) -> Bool {
            guard let mask = masks[ObjectIdentifier(live)] else { return false }
            guard let path = mask.path else { return mask.masked }
            return !path.contains(point.applying(mask.transform), using: .evenOdd)
        }
    }

    /// A stroke of the canvas's drawing as Metal draws it: points along it, and how far its ink reaches from them.
    private struct ModelStroke {
        let bounds: CGRect
        let points: [CGPoint]
        let reach: CGFloat
    }

    private var locked: [ObjectIdentifier: IOSurface] = [:]
    private var syncLocked: [ObjectIdentifier: IOSurface] = [:]
    private var modelCache: [Int: (key: Int, strokes: [ModelStroke])] = [:]
    private var alphaCache: [ObjectIdentifier: (seed: UInt32, values: [Int: KeptAlpha])] = [:]
    /// A read kept until its tile's seed moves on: the frame it was made on, and whether the GPU was still drawing the
    /// tile then and refused it (EP237), which leaves whatever the memory held.
    private struct KeptAlpha {
        let alpha: UInt8
        let frame: Int
        let refused: Bool
    }
    /// The tiles that refused this frame's read that does not wait.
    private var refused: Set<ObjectIdentifier> = []
    private var dumps = 0
    private var lastSurfaces: [ObjectIdentifier: UInt32] = [:]
    /// The frame `lastSurfaces` was read on, and the pages read then.
    private var lastRead: (frame: Int, pages: Set<Int>) = (-1, [])
    /// Set when a point was taken for drawn because its page tile was new this frame.
    private var readNewTile = false
    /// Set when `isOnScreen` took a point for drawn from the page's drawing, not from pixels.
    private var readModel = false
    /// Whether ink that goes missing is pictured. On a full A3 page a picture holds the main thread for over half a
    /// second (EP239), which a scenario timing every frame of its writing would then measure.
    var takesEvidence = true
    private var pictures = 0
    private var lastPictureFrame = -1

    private func sample(at now: CFTimeInterval) {
        guard let page else { return }
        if watchScribbleOutline { watchOutline(at: now) }
        let active = marks.values.filter {
            if case .released = $0.expect { return false }
            return true
        }
        guard !active.isEmpty else { return }
        var pages: [Int: PageFrame] = [:]
        defer {
            unlockAll()
            var surfaces: [ObjectIdentifier: UInt32] = [:]
            for frame in pages.values { for tile in frame.tiles { surfaces[ObjectIdentifier(tile.surface)] = tile.surface.seed } }
            lastSurfaces = surfaces
            lastRead = (frames, Set(pages.keys))
        }
        var leaving: [(mark: Mark, earlier: [Int: Bool])] = []
        followed = []
        for mark in active {
            let shown: PageFrame
            if let known = pages[mark.page] { shown = known } else {
                shown = pageFrame(mark.page, in: page)
                pages[mark.page] = shown
                if shown.metal { metalFrames += 1 }
            }
            let read = judge(mark, tiles: shown, page: page, at: now)
            if mark.followed, !read.isEmpty {
                followed.append((mark, read))
            } else if case .gone = mark.expect, !read.isEmpty {
                leaving.append((mark, read))
            }
        }
        // After every read that does not wait, so that waiting here changes none of them.
        finishedWait = 0
        for (mark, earlier) in leaving {
            if let shown = pages[mark.page] { judgeLeaving(mark, earlier: earlier, tiles: shown, at: now) }
        }
        longestFinishedWait = max(longestFinishedWait, finishedWait)
    }

    /// Ink meant to go, as the screen shows it on this frame (EP237): its points on tiles the GPU has finished, where no
    /// patch of the erase stands over the page. `earlier` is what the reading that does not wait took each point for.
    private func judgeLeaving(_ mark: Mark, earlier: [Int: Bool], tiles: PageFrame, at now: CFTimeInterval) {
        var shown = 0, patched = 0, modelled = 0, twice = 0
        var bare: [CGPoint] = []
        var why: Set<String> = []
        for (index, before) in earlier {
            let point = mark.points[index]
            readModel = false
            guard let hit = isOnScreen(point, tiles: tiles) else { unreadLeaving += 1; return }
            if hit { shown += 1 } else { bare.append(point) }
            if hit, readModel { modelled += 1 }
            if hit, mark.followed, isDrawnTwice(point, tiles: tiles) { twice += 1 }
            let under = tiles.candidates(point).contains {
                let tile = tiles.tiles[$0]
                return tile.live == nil && tile.frame.contains(point) && tiles.isPatched(point, on: tile)
            } || tiles.metalMask?.hides(point) ?? false
            if under { patched += 1 }
            if hit != before { why.insert(under ? "patch" : difference(at: point, tiles: tiles)) }
        }
        mark.leaving.read(shown: shown, of: earlier.count, at: now)
        if patched > 0 {
            if mark.patchUpAt == nil { mark.patchUpAt = now }
            mark.patchDownAt = nil
        } else if mark.patchUpAt != nil, mark.patchDownAt == nil {
            mark.patchDownAt = now
        }
        var step = StressRemovalStep(ms: (now - scenarioStart) * 1000, shown: shown, earlier: earlier.values.filter { $0 }.count,
                                     patched: patched, points: earlier.count,
                                     why: why.isEmpty ? nil : why.sorted().joined(separator: ", "), modelled: modelled, twice: twice,
                                     copy: mark.followed && !bare.isEmpty && patched == 0
                                         ? copyState(at: bare, tiles: tiles, page: mark.page) : nil)
        if mark.followed {
            let strengths = earlier.keys.sorted().map { strength(at: mark.points[$0], tiles: tiles) }
            step.pageAlpha = strengths.map(\.page)
            step.pageTiles = strengths.map(\.over)
            step.copyAlpha = strengths.map(\.copy)
        }
        if mark.steps.count < 200, mark.steps.last?.isSame(as: step) != true { mark.steps.append(step) }
    }

    /// Why the reading that does not wait differs at `point` from the tile once the GPU has finished it:
    /// "refused" when the GPU was still drawing the tile and refused that read, "mid-draw" when it allowed it but had
    /// not finished, and " kept" after either when that read was made on an earlier frame and kept since.
    private func difference(at point: CGPoint, tiles: PageFrame) -> String {
        for n in tiles.candidates(point) {
            let tile = tiles.tiles[n]
            guard tile.frame.insetBy(dx: -0.5, dy: -0.5).contains(point), let spot = Self.pixel(at: point, in: tile),
                  let kept = alphaCache[ObjectIdentifier(tile.surface)]?.values[spot.key],
                  let finished = finishedAlpha(at: point, in: tile), (kept.alpha > 24) != (finished > 24) else { continue }
            return (kept.refused ? "refused" : "mid-draw") + (kept.frame == frames ? "" : " kept")
        }
        return "other"
    }

    private func unlockAll() {
        for surface in locked.values { surface.unlock(options: [.readOnly, .avoidSync], seed: nil) }
        for surface in syncLocked.values { surface.unlock(options: .readOnly, seed: nil) }
        locked = [:]
        syncLocked = [:]
        refused = []
    }

    /// Returns what each point read on this frame was taken for.
    @discardableResult
    private func judge(_ mark: Mark, tiles: PageFrame, page: StressPage, at now: CFTimeInterval) -> [Int: Bool] {
        // A point counts once the Pencil has passed it, or once the stroke is down (ink already there).
        let lifted = mark.liftedAt != nil
        let goneExpected: Bool
        if case .gone = mark.expect { goneExpected = true } else { goneExpected = false }
        var inked: [Int: Bool] = [:]
        var due = 0
        // Landed ink on a page tile PencilKit made this very frame, while Metal draws the page, is taken from the
        // canvas's drawing for this one frame, as it is where there is no tile yet (EP144): the tile is not drawn yet.
        // The next frame reads its pixels, and ink bare there has been gone since this frame, not since the next.
        var newTile: Set<Int> = [], unread: Set<Int> = []
        for index in mark.points.indices where lifted || mark.drawnAt[index] != nil {
            due += 1
            guard tiles.visible.contains(mark.points[index]) else {
                if mark.firstSeen[index] == nil { mark.dueOffScreen.insert(index) }
                continue
            }
            readNewTile = false
            var hit = isInked(mark.points[index], tiles: tiles, sync: false, pageOnly: false,
                              newTileIsUndrawn: mark.landedAt != nil && !goneExpected && !mark.newTilePoints.contains(index))
            if hit, readNewTile { newTile.insert(index) }
            // A point of landed ink read as bare is read again once the GPU has finished writing to its tile, so a
            // tile caught mid-draw is not taken for ink gone. (Ink not yet seen is judged on the fast read: waiting for
            // the GPU there would slow the app the sampler is timing. Ink meant to go is read again, always waiting,
            // in `judgeLeaving`; the fast read of it here is only reported.)
            if !hit, !goneExpected, mark.landedAt != nil, mark.firstSeen[index] != nil {
                unconfirmed = false
                hit = isInked(mark.points[index], tiles: tiles, sync: true, pageOnly: false)
                if !hit, unconfirmed { unconfirmed = false; unread.insert(index); continue }
            }
            inked[index] = hit
        }
        // Bare now, and drawn on the frame before only by its new tile's leave: gone since that frame.
        let goneSince = mark.newTilePoints.contains(where: { inked[$0] == false }) ? mark.newTileAt : nil
        // A point that could not be read this frame keeps waiting for its read.
        let waiting = mark.newTilePoints.intersection(unread)
        mark.newTilePoints = newTile.union(waiting)
        mark.newTileAt = mark.newTilePoints.isEmpty ? nil : (waiting.isEmpty ? now : mark.newTileAt ?? now)
        guard due > 0 else { return inked }
        offScreenSamples += due - inked.count
        for (index, hit) in inked where hit && mark.firstSeen[index] == nil { mark.firstSeen[index] = now }
        let judged = inked.count
        guard judged > 0 else { return inked }
        mark.everOnScreen = true
        let shown = inked.values.filter { $0 }.count
        if Double(shown) >= 0.5 * Double(judged) { mark.everShown = true }
        switch mark.expect {
        case .released:
            return inked
        case .gone:
            mark.earlierLeaving.read(shown: shown, of: judged, at: now)
        case .visible:
            if mark.liftedAt != nil, mark.pageDrawnAt == nil {
                let onPage = inked.keys.filter { isInked(mark.points[$0], tiles: tiles, sync: false, pageOnly: true) }.count
                if Double(onPage) >= 0.8 * Double(judged) { mark.pageDrawnAt = now }
            }
            if mark.landedAt == nil {
                let seen = mark.firstSeen.filter { $0 != nil }.count
                if mark.liftedAt != nil, Double(seen) >= 0.8 * Double(mark.points.count), Double(shown) >= 0.8 * Double(judged) {
                    mark.landedAt = now
                }
                return inked
            }
            let hidden = Double(judged - shown) / Double(judged)
            if shown < judged {
                if var run = mark.run {
                    run.frames += 1
                    run.worst = max(run.worst, hidden)
                    mark.run = run
                } else {
                    let hiddenPoints = inked.filter { !$0.value }.map { mark.points[$0.key] }
                    // A picture for the first few, one a frame: drawing one costs the frame tens of milliseconds.
                    let picture = takesEvidence && pictures < 8 && lastPictureFrame != frames
                        ? capture(mark: mark, hidden: hiddenPoints, tiles: tiles.tiles, at: now) : nil
                    if picture != nil { pictures += 1; lastPictureFrame = frames }
                    let screen = screenBox(hiddenPoints, page: mark.page)
                    mark.run = (goneSince ?? now, goneSince == nil ? 1 : 2, hidden,
                                model(page: mark.page, in: page) + (tiles.metal ? " Page drawn by Metal." : "")
                                + tileState(hiddenPoints.first, in: tiles), picture, screen)
                    // The layers as they were, for the first two times in a scenario.
                    if takesEvidence, dumps < 2, let canvas = page.canvas(mark.page) {
                        dumps += 1
                        var lines: [String] = []
                        func walk(_ layer: CALayer, depth: Int) {
                            let contents = layer.contents.map { "\(type(of: $0 as AnyObject))" } ?? "-"
                            lines.append(String(repeating: "  ", count: depth) + "\(type(of: layer)) delegate=\(layer.delegate.map { "\(type(of: $0))" } ?? "-") hidden=\(layer.isHidden) opacity=\(layer.opacity) frame=\(layer.frame) contents=\(contents) mask=\(layer.mask != nil)")
                            for sub in layer.sublayers ?? [] { walk(sub, depth: depth + 1) }
                        }
                        walk(canvas.layer, depth: 0)
                        let name = "\(scenario)-layers-\(dumps).txt"
                        if (try? lines.joined(separator: "\n").write(to: StressRun.directory.appendingPathComponent(name), atomically: true,
                                                                     encoding: .utf8)) != nil { evidence.append(name) }
                    }
                }
            } else {
                close(mark, at: now)
            }
        }
        return inked
    }

    private func close(_ mark: Mark, at now: CFTimeInterval) {
        guard let run = mark.run else { return }
        mark.run = nil
        hiddenRuns.append(StressHiddenRun(mark: "\(mark.label) (page \(mark.page + 1))", start: run.start - scenarioStart,
                                          durationMs: (now - run.start) * 1000, frames: run.frames,
                                          worstHiddenFraction: run.worst, model: run.model, evidence: run.evidence,
                                          screen: run.screen))
    }

    func finishRuns(at now: CFTimeInterval = CACurrentMediaTime()) { marks.values.forEach { close($0, at: now) } }

    private func watchOutline(at now: CFTimeInterval) {
        guard let controller = page?.controller else { return }
        let outline = controller.scribbleOutline
        let shownNow = outline.superlayer != nil && outline.path != nil && !outline.isHidden && outline.opacity > 0
        if shownNow, !scribbleOutlineShown {
            if scribbleOutlineFirstShown == nil { scribbleOutlineFirstShown = now }
            // Came back while the same scribble is still being written: the outline flickered.
            if scribbleOutlineHiddenSince != nil, controller.livePen.writing != nil { scribbleOutlineFlickers += 1 }
            scribbleOutlineHiddenSince = nil
        } else if !shownNow, scribbleOutlineShown {
            scribbleOutlineHiddenSince = now
        }
        if controller.livePen.writing == nil, !shownNow { scribbleOutlineHiddenSince = nil }
        scribbleOutlineShown = shownNow
    }

    func resetScribbleOutline() {
        scribbleOutlineFlickers = 0; scribbleOutlineFirstShown = nil; scribbleOutlineHiddenSince = nil
    }

    // MARK: Reading pixels

    private func pageFrame(_ index: Int, in page: StressPage) -> PageFrame {
        guard let canvas = page.canvas(index), let window = canvas.window, Self.shows(canvas, upTo: nil) else {
            return PageFrame(tiles: [], metal: false, model: [], visible: .null)
        }
        let pdfView = page.controller.pdfView
        let shown = pdfView.convert(pdfView.bounds, to: window).intersection(window.bounds).insetBy(dx: 4, dy: 4)
        let visible = shown.isNull ? CGRect.null : canvas.pageSpace.convert(shown, from: window)
        let metal = canvas.subviews.contains { NSStringFromClass(type(of: $0)).contains("TiledCanvasView") && !$0.isHidden && $0.alpha > 0.01 }
        let tiles = self.tiles(page: index, in: page, metal: metal)
        var frame = PageFrame(tiles: tiles, metal: metal, model: metal ? model(of: canvas, page: index) : [], visible: visible)
        if metal, lastRead.frame == frames - 1, lastRead.pages.contains(index) {
            frame.newSurfaces = Set(tiles.filter { $0.live == nil }.map { ObjectIdentifier($0.surface) }
                .filter { lastSurfaces[$0] == nil })
        }
        if let inkView = page.inkView(index) {
            for view in canvas.subviews where !(view is PKCanvasView) {
                guard let mask = Self.shapeMask(of: view.layer, from: inkView.layer) else { continue }
                frame.pageMasks[ObjectIdentifier(view.layer)] = mask
                if metal, NSStringFromClass(type(of: view)).contains("TiledCanvasView") { frame.metalMask = mask }
            }
        }
        frame.index()
        return frame
    }

    /// The holes cut in `host` for an erase's patches (`PageInkView.maskErasePatches`), to test page points against.
    /// The picture a scribble's cut masks the page with is not a shape, and is not read.
    private static func shapeMask(of host: CALayer, from page: CALayer) -> ShapeMask? {
        guard let mask = host.mask as? CAShapeLayer, let path = mask.path else { return nil }
        let origin = page.convert(CGPoint.zero, to: host)
        let x = page.convert(CGPoint(x: 1, y: 0), to: host), y = page.convert(CGPoint(x: 0, y: 1), to: host)
        return ShapeMask(path: path, transform: CGAffineTransform(a: x.x - origin.x, b: x.y - origin.y, c: y.x - origin.x,
                                                                  d: y.y - origin.y, tx: origin.x - host.bounds.minX,
                                                                  ty: origin.y - host.bounds.minY))
    }

    /// The canvas's strokes in ink that shows, as Metal draws them, read again only when the drawing changes.
    private func model(of canvas: PKCanvasView, page index: Int) -> [ModelStroke] {
        let strokes = canvas.drawing.strokes
        var hasher = Hasher()
        for stroke in strokes {
            hasher.combine(stroke.path.creationDate)
            hasher.combine(stroke.path.count)
            hasher.combine(InkKeepsEveryStrokeTests.alpha(stroke.ink.color) > 0.01)
            hasher.combine(stroke.transform.tx); hasher.combine(stroke.transform.ty); hasher.combine(stroke.transform.a)
        }
        let key = hasher.finalize()
        if let cached = modelCache[index], cached.key == key { return cached.strokes }
        let model = strokes.filter { InkKeepsEveryStrokeTests.alpha($0.ink.color) > 0.01 }.map { stroke -> ModelStroke in
            let scale = sqrt(abs(stroke.transform.a * stroke.transform.d - stroke.transform.b * stroke.transform.c))
            let points = stroke.path.interpolatedPoints(by: .distance(1.5)).map { $0.location.applying(stroke.transform) }
            let width = stroke.path.map(\.size.width).max() ?? 2
            let reach = max(1, width * scale / 2) + 1.2
            return ModelStroke(bounds: stroke.renderBounds.insetBy(dx: -reach, dy: -reach), points: points, reach: reach)
        }
        modelCache[index] = (key, model)
        return model
    }

    /// The tiles of the page canvas and of the live pen's layers that the screen shows. While the Pencil is down
    /// (`metal`), PencilKit hides the page's tiles and its Metal view draws their textures instead (checked against a
    /// recording of the screen), so the page's tiles are read then though hidden.
    private func tiles(page index: Int, in page: StressPage, metal: Bool) -> [Tile] {
        guard let inkView = page.inkView(index), let canvas = page.canvas(index), inkView.window != nil,
              Self.shows(canvas, upTo: nil) else { return [] }
        var tiles: [Tile] = []
        func walk(_ layer: CALayer, live: PKCanvasView?, host: ObjectIdentifier?) {
            for sublayer in layer.sublayers ?? [] where sublayer.opacity > 0 && (!sublayer.isHidden || (metal && live == nil)) {
                var owner = live
                if let view = sublayer.delegate as? PKCanvasView, view !== canvas {
                    guard Self.shows(view, upTo: canvas) else { continue }
                    owner = view
                } else if live == nil, let view = sublayer.delegate as? UIView,
                          NSStringFromClass(type(of: view)).contains("TiledCanvasView") {
                    continue
                }
                if let contents = sublayer.contents, let surface = contents as AnyObject as? IOSurface {
                    tiles.append(Tile(frame: sublayer.convert(sublayer.bounds, to: inkView.layer), surface: surface, live: owner,
                                      host: owner == nil ? host ?? ObjectIdentifier(sublayer) : nil))
                }
                walk(sublayer, live: owner, host: host ?? ObjectIdentifier(sublayer))
            }
        }
        walk(canvas.layer, live: nil, host: nil)
        return tiles
    }

    /// Whether `view` and its superviews up to `top` are shown at all.
    private static func shows(_ view: UIView, upTo top: UIView?) -> Bool {
        var current: UIView? = view
        while let v = current, v !== top {
            if v.isHidden || v.alpha <= 0.01 { return false }
            current = v.superview
        }
        return true
    }

    private func isOnScreen(_ point: CGPoint, page index: Int, in page: StressPage) -> Bool {
        guard let canvas = page.canvas(index), let window = canvas.window else { return false }
        let inWindow = canvas.pageSpace.convert(point, to: window)
        let pdfFrame = page.controller.pdfView.convert(page.controller.pdfView.bounds, to: window)
        return pdfFrame.insetBy(dx: 4, dy: 4).contains(inWindow) && window.bounds.contains(inWindow)
    }

    /// `newTileIsUndrawn` lets a page tile PencilKit made this very frame count as not yet drawn (EP144), which sets
    /// `readNewTile`: the caller must read the point from its pixels on the next frame.
    private func isInked(_ point: CGPoint, tiles shown: PageFrame, sync: Bool, pageOnly: Bool,
                         newTileIsUndrawn: Bool = false) -> Bool {
        var pageTiles = 0, newTiles = 0
        for n in shown.candidates(point) {
            let tile = shown.tiles[n]
            guard tile.frame.insetBy(dx: -0.5, dy: -0.5).contains(point) else { continue }
            if let live = tile.live {
                if pageOnly || shown.isMasked(point, on: live) { continue }
            } else {
                pageTiles += 1
                if shown.newSurfaces.contains(ObjectIdentifier(tile.surface)) { newTiles += 1 }
            }
            if alpha(at: point, in: tile, sync: sync) > 24 { return true }
        }
        // A page tile not yet drawn while Metal draws the page: Metal draws the canvas's strokes there itself. That is
        // a point with no page tile at all, or one whose every page tile is new this frame and reads bare: PencilKit
        // has made the tile and not drawn it yet. A new tile is given that one frame only (see `judge`).
        guard shown.metal, pageTiles == 0 || (newTileIsUndrawn && newTiles == pageTiles) else { return false }
        if Self.metalDraws(point, in: shown) {
            if pageTiles > 0 { readNewTile = true }
            return true
        }
        return false
    }

    /// Whether the canvas's drawing, which Metal draws while the Pencil is down, has ink at `point`.
    private static func metalDraws(_ point: CGPoint, in shown: PageFrame) -> Bool {
        shown.model.contains { stroke in
            stroke.bounds.contains(point) && stroke.points.contains { hypot($0.x - point.x, $0.y - point.y) <= stroke.reach }
        }
    }

    /// Whether the screen shows ink at `point` (EP237): on a tile the GPU has finished, and not on one of the page's own
    /// under a patch of the erase, where the patch's tiles show instead. Nil when a tile there could not be waited for on
    /// this frame.
    private func isOnScreen(_ point: CGPoint, tiles shown: PageFrame) -> Bool? {
        var pageTiles = 0
        var unread = false
        for n in shown.candidates(point) {
            let tile = shown.tiles[n]
            guard tile.frame.insetBy(dx: -0.5, dy: -0.5).contains(point) else { continue }
            if let live = tile.live {
                if shown.isMasked(point, on: live) { continue }
            } else {
                pageTiles += 1
                if shown.isPatched(point, on: tile) { continue }
            }
            guard let alpha = finishedAlpha(at: point, in: tile) else { unread = true; continue }
            if alpha > 24 { return true }
        }
        if unread { return nil }
        guard shown.metal, pageTiles == 0, !(shown.metalMask?.hides(point) ?? false) else { return false }
        readModel = Self.metalDraws(point, in: shown)
        return readModel
    }

    /// A live pen layer handing its stroke over is masked off the page's tiles already redrawn (EP103).
    private static func isMasked(_ point: CGPoint, on view: PKCanvasView) -> Bool {
        // A live layer is a subview of the page canvas, whose superview is the page's ink view (page points).
        guard let mask = view.layer.mask as? CAShapeLayer, let inkView = view.superview?.superview,
              let path = mask.path else { return view.layer.mask != nil }
        let local = inkView.layer.convert(point, to: view.layer)
        let bounds = view.layer.bounds
        return !path.contains(CGPoint(x: local.x - bounds.minX, y: local.y - bounds.minY), using: .evenOdd)
    }

    /// The highest alpha in the 5 by 5 pixels at `point` (about 2 pt across at the usual ink scale), so the fountain
    /// pen's thinnest strokes, and its small shift from the Pencil's own path, still read as ink.
    private func alpha(at point: CGPoint, in tile: Tile, sync: Bool) -> UInt8 {
        let surface = tile.surface
        guard let spot = Self.pixel(at: point, in: tile) else { return 0 }
        // A tile's pixels change only with its seed (as the live pen's handover relies on, EP103), so a read is kept
        // until the seed moves on. A read that waits for the GPU is always made afresh.
        let id = ObjectIdentifier(surface), seed = surface.seed
        if !sync, let cached = alphaCache[id], cached.seed == seed, let value = cached.values[spot.key] { return value.alpha }
        if sync {
            if syncLocked[id] == nil {
                // Out of waits this frame: the point cannot be confirmed, so it is not judged on this frame.
                guard syncBudget > 0 else { unconfirmed = true; return 0 }
                syncBudget -= 1
                surface.lock(options: .readOnly, seed: nil)
                syncLocked[id] = surface
            }
        } else if locked[ObjectIdentifier(surface)] == nil {
            if surface.lock(options: [.readOnly, .avoidSync], seed: nil) != KERN_SUCCESS { refused.insert(id) }
            locked[ObjectIdentifier(surface)] = surface
        }
        let best = Self.highestAlpha(of: surface, x: spot.x, y: spot.y)
        if alphaCache[id]?.seed != seed { alphaCache[id] = (seed, [:]) }
        alphaCache[id]?.values[spot.key] = KeptAlpha(alpha: best, frame: frames, refused: !sync && refused.contains(id))
        return best
    }

    /// The same once the GPU has finished drawing the tile (EP237), always read afresh. Nil when the frame has no waits
    /// left. It is not kept, so that the reads that do not wait stay as they are without it.
    private func finishedAlpha(at point: CGPoint, in tile: Tile) -> UInt8? {
        guard let spot = Self.pixel(at: point, in: tile) else { return 0 }
        let id = ObjectIdentifier(tile.surface)
        if syncLocked[id] == nil {
            guard finishedBudget > 0 else { return nil }
            finishedBudget -= 1
            let began = CACurrentMediaTime()
            let locked = tile.surface.lock(options: .readOnly, seed: nil)
            finishedWait += CACurrentMediaTime() - began
            guard locked == KERN_SUCCESS else { return nil }
            syncLocked[id] = tile.surface
        }
        return Self.highestAlpha(of: tile.surface, x: spot.x, y: spot.y)
    }

    /// The pixel of `tile` at `point`, and the key its alpha is kept under; nil off the tile, or for pixels that are not
    /// 4 bytes each.
    private static func pixel(at point: CGPoint, in tile: Tile) -> (x: Int, y: Int, key: Int)? {
        guard tile.surface.bytesPerElement == 4 else { return nil }
        let width = tile.surface.width, height = tile.surface.height
        let fx = (point.x - tile.frame.minX) / tile.frame.width
        var fy = (point.y - tile.frame.minY) / tile.frame.height
        if !StressRun.rowsTopDown { fy = 1 - fy }
        let x = Int(fx * CGFloat(width)), y = Int(fy * CGFloat(height))
        guard x >= -2, y >= -2, x < width + 2, y < height + 2 else { return nil }
        return (x, y, (x + 4) * 65536 + (y + 4))
    }

    private static func highestAlpha(of surface: IOSurface, x cx: Int, y cy: Int) -> UInt8 {
        let width = surface.width, height = surface.height, row = surface.bytesPerRow
        let bytes = surface.baseAddress.assumingMemoryBound(to: UInt8.self)
        var best: UInt8 = 0
        for y in max(0, cy - 2)...min(height - 1, cy + 2) {
            let line = y * row + 3
            for x in max(0, cx - 2)...min(width - 1, cx + 2) where bytes[line + x * 4] > best {
                best = bytes[line + x * 4]
            }
        }
        return best
    }

    /// Whether the page's own tiles hold no ink at `point` this moment, whatever the GPU is still drawing (the self-check).
    func isBareWithoutWaiting(_ point: CGPoint, page index: Int) -> Bool {
        guard let page else { return false }
        return pageFrame(index, in: page).tiles.filter { $0.live == nil && $0.frame.contains(point) }.allSatisfy { tile in
            guard let spot = Self.pixel(at: point, in: tile) else { return true }
            let options: IOSurfaceLockOptions = [.readOnly, .avoidSync]
            let locked = tile.surface.lock(options: options, seed: nil) == KERN_SUCCESS
            defer { if locked { tile.surface.unlock(options: options, seed: nil) } }
            return Self.highestAlpha(of: tile.surface, x: spot.x, y: spot.y) <= 24
        }
    }

    /// The page's own tiles over `points` of page `index` now, for the self-check to draw on.
    func pageSurfaces(over points: [CGPoint], page index: Int) -> [IOSurface] {
        guard let page else { return [] }
        return pageFrame(index, in: page).tiles.filter { tile in tile.live == nil && points.contains { tile.frame.contains($0) } }
            .map(\.surface)
    }

    /// The tiles over `point` as read this frame, for a hidden run's report: which canvas, whether its surface or its
    /// seed changed since the frame before, and what it reads there.
    private func tileState(_ point: CGPoint?, in shown: PageFrame) -> String {
        guard let point else { return "" }
        let over = shown.candidates(point).map { shown.tiles[$0] }.filter { $0.frame.insetBy(dx: -0.5, dy: -0.5).contains(point) }
        let parts = over.map { tile -> String in
            let id = ObjectIdentifier(tile.surface)
            let seenBefore = lastSurfaces[ObjectIdentifier(tile.surface)]
            return "\(tile.live == nil ? "page" : (shown.isMasked(point, on: tile.live!) ? "live(masked)" : "live")) seed \(tile.surface.seed)"
                + (seenBefore == nil ? " new surface" : (seenBefore == tile.surface.seed ? "" : " seed moved"))
                + " alpha \(alpha(at: point, in: tile, sync: true))" + (alphaCache[id] == nil ? "" : "")
        }
        return " Tiles over the first point: " + (parts.isEmpty ? "none" : parts.joined(separator: "; ")) + "."
    }

    /// What the app holds for `index` now, for a hidden run's report.
    private func model(page index: Int, in page: StressPage) -> String {
        let controller = page.controller
        let shown = page.shown(index)
        let clear = shown.filter { InkKeepsEveryStrokeTests.alpha($0.ink.color) == 0 }.count
        let live = page.inkView(index)?.livePenViews ?? []
        return "canvas \(shown.count) strokes (\(clear) clear), saved \(page.saved(index).count); live pen \(controller.livePen.strokes.count) "
            + "strokes, \(live.filter { !$0.isHidden }.count) of \(live.count) layers showing; pending edits \(controller.pendingInkEdits.count), "
            + "in flight \(controller.inkFlights.flights.count), canvas hidden \(page.canvas(index)?.isHidden ?? true), "
            + "ink scale \(page.inkView(index).map { String(format: "%.2f", $0.inkScale) } ?? "-")."
    }

    // MARK: Evidence

    /// A picture of the page as the sampler read it: every shown tile over white, the mark's hidden points ringed red.
    private func capture(mark: Mark, hidden: [CGPoint], tiles: [Tile], at now: CFTimeInterval) -> String? {
        guard let page, let inkView = page.inkView(mark.page) else { return nil }
        let size = inkView.bounds.size
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.5
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            for tile in tiles {
                if let live = tile.live, Self.isMasked(CGPoint(x: tile.frame.midX, y: tile.frame.midY), on: live) { continue }
                guard let cg = Self.image(of: tile.surface) else { continue }
                UIImage(cgImage: cg).draw(in: tile.frame)
            }
            UIColor.systemGreen.setStroke()
            for point in mark.points where !hidden.contains(point) {
                UIBezierPath(ovalIn: CGRect(x: point.x - 3, y: point.y - 3, width: 6, height: 6)).stroke()
            }
            UIColor.red.setStroke()
            for point in hidden {
                let ring = UIBezierPath(ovalIn: CGRect(x: point.x - 6, y: point.y - 6, width: 12, height: 12))
                ring.lineWidth = 2
                ring.stroke()
            }
            let caption = String(format: "%@: %@ at %.2f s, %d of %d points not drawn", scenario, mark.label, now - scenarioStart,
                                 hidden.count, mark.points.count) as NSString
            caption.draw(at: CGPoint(x: 8, y: 8), withAttributes: [.font: UIFont.systemFont(ofSize: 11), .foregroundColor: UIColor.red])
        }
        let name = "\(scenario)-hidden-\(evidence.count + 1).png"
        guard let data = image.pngData(), (try? data.write(to: StressRun.directory.appendingPathComponent(name))) != nil else { return nil }
        evidence.append(name)
        return name
    }

    private static func image(of surface: IOSurface) -> CGImage? {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let data = Data(bytes: surface.baseAddress, count: surface.bytesPerRow * surface.height)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: surface.width, height: surface.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: surface.bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// The whole page as the sampler reads it now, for the self-check and a scenario's closing picture.
    func picture(page index: Int, name: String) -> String? {
        guard let page, let inkView = page.inkView(index) else { return nil }
        let tiles = pageFrame(index, in: page).tiles
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.5
        let image = UIGraphicsImageRenderer(size: inkView.bounds.size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(inkView.bounds)
            for tile in tiles {
                if let cg = Self.image(of: tile.surface) { UIImage(cgImage: cg).draw(in: tile.frame) }
            }
        }
        guard let data = image.pngData(), (try? data.write(to: StressRun.directory.appendingPathComponent(name))) != nil else { return nil }
        evidence.append(name)
        return name
    }

    /// Whether ink is drawn at `point` on `pageIndex` this moment (for one-off checks between frames).
    func inkedNow(_ point: CGPoint, page pageIndex: Int) -> Bool? {
        guard let page else { return nil }
        guard isOnScreen(point, page: pageIndex, in: page) else { return nil }
        let shown = pageFrame(pageIndex, in: page)
        defer { unlockAll() }
        return isInked(point, tiles: shown, sync: true, pageOnly: false)
    }
}

/// Keeps the display link from holding the sampler.
private final class StressFrameTarget: NSObject {
    weak var sampler: StressFrameSampler?
    init(_ sampler: StressFrameSampler) { self.sampler = sampler }
    @objc func frame(_ link: CADisplayLink) {
        MainActor.assumeIsolated { sampler?.frame(link) }
    }
}

/// Time the test spends on the main thread reading and checking (the saved drawing, points along strokes), which a
/// frame gap would otherwise charge to the app. The sampler takes it off the gap it falls in. Only the main thread
/// draws, reads and checks, so the counts need no lock.
enum StressHarnessTime {
    nonisolated(unsafe) private static var pending: CFTimeInterval = 0
    nonisolated(unsafe) private static var depth = 0

    static func measure<T>(_ body: () throws -> T) rethrows -> T {
        depth += 1
        let start = CACurrentMediaTime()
        defer {
            depth -= 1
            if depth == 0 { pending += CACurrentMediaTime() - start }
        }
        return try body()
    }

    /// The harness time since the last call.
    static func take() -> CFTimeInterval {
        defer { pending = 0 }
        return pending
    }
}
