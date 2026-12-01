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
        #expect(!PresentMotion.abrupt(whole, frame(CGRect(x: 0, y: 0, width: 320, height: 480))))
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

    private func frame(_ rect: CGRect) -> PresentFrame {
        PresentFrame(view: PresentedView(screen: .page(.init(documentID: document, framing: "presenterPage",
            focusedPageIndex: 0, visibleRect: rect, margin: 0,
            pages: [.init(pageIndex: 0, frame: CGRect(x: 0, y: 0, width: 400, height: 600), inkRevision: 0)],
            liveStrokes: [], laser: nil, laserTrail: []))), session: session, pages: [])
    }
}
