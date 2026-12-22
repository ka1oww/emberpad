#if DEBUG
import PencilKit
import XCTest
@testable import EmberPad

/// EP223 stage 0: the engine's ink beside PencilKit's for the same strokes (EP222 report 4.9). The engine is a
/// Debug-only spike; these hold its look to the pass mark and its pieces to what PencilKit records.
@MainActor
final class InkEngineLookTests: XCTestCase {
    private var windows: [UIWindow] = []

    override func tearDown() async throws {
        windows.forEach { $0.isHidden = true }
        windows.removeAll()
        try await super.tearDown()
    }

    func testMarkerProbe() throws {
        for width in Theme.highlighterWidths {
            let stroke = try recordedHighlight(width: width)
            let p = stroke.path[stroke.path.count / 2]
            print("EP223 marker width \(width): size \(p.size) opacity \(p.opacity) azimuth \(p.azimuth) altitude \(p.altitude) force \(p.force) ink \(stroke.ink.color) type \(stroke.ink.inkType.rawValue) transform \(stroke.transform) mask \(stroke.mask != nil)")
        }
    }

    // MARK: Helpers

    /// A highlight drawn through PencilKit's own drawing recogniser with EmberPad's highlighter tool `width` wide, as
    /// PencilKit records it.
    private func recordedHighlight(width: CGFloat) throws -> PKStroke {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication })
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        let canvas = PKCanvasView(frame: window.bounds)
        canvas.drawingPolicy = .pencilOnly
        canvas.backgroundColor = .white
        // EmberPad's highlighter tool (`ToolSettings.pencilTool(for: .highlighter)`) in its default yellow.
        canvas.tool = PKInkingTool(.marker, color: UIColor.emberHighlighterYellow.withAlphaComponent(Theme.highlighterDefaultOpacity),
                                   width: width)
        let root = UIViewController()
        root.view.addSubview(canvas)
        window.rootViewController = root
        window.isHidden = false
        windows.append(window)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let recognizer = canvas.drawingGestureRecognizer
        let points = (0...80).map { CGPoint(x: 60 + CGFloat($0) * 5, y: 200 + CGFloat($0) * 0.2) }
        let touch = PencilTouchStub(window: window, view: canvas, at: canvas.convert(points[0], to: nil))
        _ = recognizer.delegate?.gestureRecognizer?(recognizer, shouldReceive: touch)
        recognizer.touchesBegan([touch], with: PencilEventStub(touch))
        for point in points.dropFirst() {
            touch.point = canvas.convert(point, to: nil)
            touch.time = ProcessInfo.processInfo.systemUptime
            touch.stubPhase = .moved
            recognizer.touchesMoved([touch], with: PencilEventStub(touch))
            RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 240))
        }
        touch.time = ProcessInfo.processInfo.systemUptime
        touch.stubPhase = .ended
        recognizer.touchesEnded([touch], with: PencilEventStub(touch))
        let end = Date().addingTimeInterval(3)
        while canvas.drawing.strokes.isEmpty, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return try XCTUnwrap(canvas.drawing.strokes.last)
    }
}
#endif
