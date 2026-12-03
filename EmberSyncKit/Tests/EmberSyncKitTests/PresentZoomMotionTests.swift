import CoreGraphics
import Foundation
import Testing
@testable import EmberSyncKit

@Suite struct PresentZoomMotionTests {
    private let session = UUID()
    private let document = UUID()

    @Test func suddenZoomIsSymmetricAndSlowZoomDoesNotDissolve() {
        let whole = frame(CGRect(x: 0, y: 0, width: 400, height: 600))
        let zoomed = frame(CGRect(x: 0, y: 0, width: 200, height: 300))
        #expect(PresentMotion.abrupt(whole, zoomed))
        #expect(PresentMotion.abrupt(zoomed, whole))
        #expect(!PresentMotion.abrupt(whole, frame(CGRect(x: 0, y: 0, width: 390, height: 585))))
        #expect(!PresentMotion.abrupt(whole, frame(CGRect(x: 0, y: 0, width: 350, height: 525))))
        #expect(PresentMotion.abrupt(whole, frame(CGRect(x: 0, y: 0, width: 320, height: 480))))
    }

    @Test func aLargePanDissolvesButAnOrdinaryScrollDoesNot() {
        let whole = frame(CGRect(x: 0, y: 0, width: 400, height: 600))
        #expect(PresentMotion.abrupt(whole, frame(CGRect(x: 201, y: 0, width: 400, height: 600))))
        #expect(PresentMotion.abrupt(whole, frame(CGRect(x: 0, y: 301, width: 400, height: 600))))
        #expect(!PresentMotion.abrupt(whole, frame(CGRect(x: 10, y: 20, width: 400, height: 600))))
    }

    @Test func changingTheAnchorPageDoesNotCauseAFalseDissolve() {
        var a = frame(CGRect(x: 0, y: 616, width: 400, height: 600))
        var b = frame(CGRect(x: 0, y: 0, width: 400, height: 600))
        guard case .page(var pa) = a.view.screen, case .page(var pb) = b.view.screen else { return }
        pa.pages.append(.init(pageIndex: 1, frame: CGRect(x: 0, y: 616, width: 400, height: 600), inkRevision: 0))
        pb.pages = [.init(pageIndex: 1, frame: CGRect(x: 0, y: 0, width: 400, height: 600), inkRevision: 0)]
        a.view.screen = .page(pa)
        b.view.screen = .page(pb)
        #expect(!PresentMotion.abrupt(a, b))
    }

    @Test func anExplicitSnapshotIsACutRatherThanADissolve() {
        var motion = PresentMotion()
        motion.add(frame(CGRect(x: 0, y: 0, width: 400, height: 600)), time: 0, cut: true)
        motion.add(frame(CGRect(x: 0, y: 0, width: 100, height: 150)), time: 0.03, cut: true)
        #expect(motion.samples.count == 1)
        #expect(motion.samples.first?.beginsDissolve == false)
    }

    // PDFKit's unchanged iPadOS 26.5 limits are 0.1...20; MirrorThrottle captures at 30 Hz.
    // Continuous log-scale travel avoids the old test's single-sample teleport. These are synthetic
    // stress trajectories, not captured finger motion. A 0.8 s full-range sweep is 24 captured steps.
    private static func sweep(from: Double, to: Double, steps: Int) -> [Double] {
        (0...steps).map { from * pow(to / from, Double($0) / Double(steps)) }
    }

    private static let aggressive = [
        sweep(from: 20, to: 0.1, steps: 24),
        sweep(from: 0.1, to: 20, steps: 24),
        sweep(from: 0.1, to: 20, steps: 12) + sweep(from: 20, to: 0.1, steps: 12).dropFirst()
    ]

    @Test(arguments: 0..<3)
    func aggressiveFullRangePinchesDissolve(_ gesture: Int) {
        let scales = Self.aggressive[gesture]
        let frames = scales.map { frame(rect(scale: $0)) }
        var motion = PresentMotion()
        motion.add(frames[0], time: 0, cut: true)
        for index in 1..<frames.count {
            let from = rect(scale: scales[index - 1]), to = rect(scale: scales[index])
            motion.add(frames[index], time: Double(index) / 30, cut: false)
            let ratio = max(scales[index] / scales[index - 1], scales[index - 1] / scales[index])
            print(String(format: "EP205 gesture=%d sample=%02d t=%.6f scale=%.6f ratio=%.6f centreJump=(%.6f,%.6f) dissolve=%@",
                         gesture, index, Double(index) / 30, scales[index], ratio,
                         abs(from.midX - to.midX), abs(from.midY - to.midY),
                         motion.samples.last?.beginsDissolve == true ? "yes" : "no"))
        }
        #expect(motion.samples.contains { $0.beginsDissolve }, "aggressive 30 Hz sweep must dissolve")
    }

    @Test(arguments: 0..<3)
    func aggressivePlaybackUsesOneBoundedFadeAndSettlesWithoutSnapBack(_ gesture: Int) throws {
        let scales = Self.aggressive[gesture]
        var scene = PresentScene()
        scene.linkOpened()
        var playback = PresentPlayback()
        var ids = Set<UInt64>()
        var lastProgress = -1.0
        var firstFade: Double?
        // 120 Hz display, 30 Hz capture, then half a second at rest. No wall-clock timing.
        for tick in 0...156 {
            let now = Double(tick) / 120
            if tick.isMultiple(of: 4), tick / 4 < scales.count {
                let index = tick / 4
                var update = PresentUpdate(seq: UInt64(index + 1))
                update.reset = index == 0
                update.time = now
                update.frame = frame(rect(scale: scales[index]))
                #expect(scene.apply(update, arrival: now) == .applied)
            }
            let shown = playback.shown(for: scene, at: now)
            let value = try #require(shown.frame)
            if let fade = shown.dissolve {
                if firstFade == nil { firstFade = now }
                ids.insert(fade.id)
                #expect(fade.progress >= lastProgress, "reversals must not restart the fade")
                #expect(fade.progress >= 0 && fade.progress < 1)
                #expect(now < 0.4, "the first 0.25 s fade must finish without extending or restarting")
                lastProgress = fade.progress
            }
            if tick >= 112 {
                #expect(shown.dissolve == nil)
                #expect(!shown.moving)
                #expect(value == frame(rect(scale: scales.last!)), "hold the final iPad framing at rest")
            }
        }
        #expect(firstFade != nil)
        #expect(ids.count == 1, "one outgoing picture for the entire continuous gesture burst")
    }

    @Test func slowAndMediumPinchesAndWritingTimePanningStayContinuous() {
        for steps in [90, 240] { // Same full range over 3 s (medium) and 8 s (slow).
            let scales = Self.sweep(from: 0.1, to: 20, steps: steps)
            for values in [scales, Array(scales.reversed())] {
                var motion = PresentMotion()
                for (index, scale) in values.enumerated() {
                    motion.add(frame(rect(scale: scale)), time: Double(index) / 30, cut: index == 0)
                    #expect(motion.samples.last?.beginsDissolve == false)
                }
            }
        }
        for scale in [0.1, 1, 20] {
            var motion = PresentMotion()
            for index in 0...90 {
                // 600 screen points/s vertical scrolling with a small diagonal writing-time drift.
                let visible = rect(scale: scale).offsetBy(dx: Double(index) * 3 / scale, dy: Double(index) * 20 / scale)
                motion.add(frame(visible), time: Double(index) / 30, cut: index == 0)
                #expect(motion.samples.last?.beginsDissolve == false)
            }
        }
    }

    @Test func aSeparatePinchAfterRestGetsItsOwnDissolve() {
        let zoomIn = Self.aggressive[1], zoomOut = Self.aggressive[0]
        var scene = PresentScene()
        scene.linkOpened()
        var playback = PresentPlayback()
        var seq: UInt64 = 0
        var ids = Set<UInt64>()
        for tick in 0...336 {
            let now = Double(tick) / 120
            var scale: Double?
            if tick.isMultiple(of: 4), tick / 4 < zoomIn.count { scale = zoomIn[tick / 4] }
            if tick >= 180, (tick - 180).isMultiple(of: 4), (tick - 180) / 4 < zoomOut.count {
                scale = zoomOut[(tick - 180) / 4]
            }
            if let scale {
                seq += 1
                var update = PresentUpdate(seq: seq)
                update.reset = seq == 1
                update.time = now
                update.frame = frame(rect(scale: scale))
                #expect(scene.apply(update, arrival: now) == .applied)
            }
            let shown = playback.shown(for: scene, at: now)
            if let fade = shown.dissolve { ids.insert(fade.id) }
            if tick >= 300 {
                #expect(shown.dissolve == nil)
                #expect(!shown.moving)
            }
        }
        #expect(ids.count == 2, "suppress the rest of a continuous burst, not the next gesture after a pause")
    }

    private func rect(scale: Double) -> CGRect {
        // Pinch about a fixed page point: scale alone must detect abrupt motion, not a contrived pan.
        CGRect(x: 200 - 200 / scale, y: 300 - 300 / scale, width: 400 / scale, height: 600 / scale)
    }

    private func frame(_ rect: CGRect) -> PresentFrame {
        PresentFrame(view: PresentedView(screen: .page(.init(documentID: document, framing: "presenterPage",
            focusedPageIndex: 0, visibleRect: rect, margin: 0,
            pages: [.init(pageIndex: 0, frame: CGRect(x: 0, y: 0, width: 400, height: 600), inkRevision: 0)],
            liveStrokes: [], laser: nil, laserTrail: []))), session: session, pages: [])
    }
}
