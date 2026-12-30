import AppKit
import AVFoundation
import EmberSyncKit
import XCTest
@testable import EmberPadCompanion

/// EP203: abrupt framing dissolves on the very same model layers the projector and recording draw.
/// The synthetic paper is red on its left half and blue on its right, so a framing error is visible in pixels.
@MainActor
final class PresentZoomTests: XCTestCase {
    private let session = UUID()
    private let document = UUID()
    private let size = CGSize(width: 400, height: 400)
    private lazy var paper = PresentAsset(kind: .pdf, bytes: Self.paper())

    func testPlaybackHoldsTheOldGeometryUntilASuddenZoomArrives() throws {
        var scene = PresentScene()
        scene.linkOpened()
        _ = scene.apply(update(1, rect: CGRect(origin: .zero, size: size)), arrival: 0)
        var playback = PresentPlayback()
        _ = playback.shown(for: scene, at: 0)
        _ = scene.apply(update(2, rect: CGRect(x: 0, y: 0, width: 200, height: 200)), arrival: 1.0 / 30)
        guard case .page(let page) = playback.shown(for: scene, at: 0.12).frame?.view.screen else { return XCTFail("no paper") }
        XCTAssertEqual(page.visibleRect.width, 400, accuracy: 0.001, "do not manufacture intermediate framing before a sudden sample")
    }

    func testALargeZoomDissolvesOnTheCPURenderedPictureAndFinishesAtRest() throws {
        let (canvas, scene) = start()
        var changed = scene
        _ = changed.apply(update(2, rect: CGRect(x: 0, y: 0, width: 200, height: 200)), arrival: 1.0 / 30)
        canvas.render(changed, status: .connected, at: 1.0 / 30)
        canvas.refresh(at: 0.1 + 1.0 / 30)
        assertColor(try pixel(canvas, x: 300), red: 0, blue: 255)
        for tick in 1...15 { canvas.refresh(at: 0.1 + 1.0 / 30 + Double(tick) / 120) }
        assertColor(try pixel(canvas, x: 300), red: 128, blue: 128)
        XCTAssertTrue(canvas.isRefreshing, "a dissolve keeps drawing even with no further samples")
        canvas.refresh(at: 0.4)
        assertColor(try pixel(canvas, x: 300), red: 255, blue: 0)
        XCTAssertFalse(canvas.isRefreshing)
    }

    /// EP254: the iPad's furthest zoom, 16 times this paper's size on the canvas: the paper's middle, where red meets
    /// blue, is where the visible rect puts it.
    func testTheFurthestZoomShowsExactlyWhatTheIPadShows() throws {
        let (canvas, scene) = start()
        var changed = scene
        _ = changed.apply(update(2, rect: CGRect(x: 190, y: 190, width: 25, height: 25)), arrival: 1.0 / 30)
        canvas.render(changed, status: .connected, at: 1.0 / 30)
        for tick in 5...60 { canvas.refresh(at: Double(tick) / 120) }
        XCTAssertFalse(canvas.isRefreshing)
        // 10 of the 25 points shown are red: 160 of the canvas's 400 pixels.
        assertColor(try pixel(canvas, x: 150), red: 255, blue: 0)
        assertColor(try pixel(canvas, x: 170), red: 0, blue: 255)
    }

    func testASmallMoveAndZoomStayContinuousWithoutADissolve() throws {
        for rect in [CGRect(x: 10, y: 0, width: 400, height: 400), CGRect(x: 20, y: 0, width: 390, height: 390)] {
            let (canvas, scene) = start()
            var changed = scene
            _ = changed.apply(update(2, rect: rect), arrival: 1.0 / 30)
            canvas.render(changed, status: .connected, at: 1.0 / 30)
            canvas.refresh(at: 0.16)
            assertColor(try pixel(canvas, x: 195), red: 0, blue: 255)
            XCTAssertFalse(canvas.isRefreshing)
        }
    }

    func testPrewarmingDoesNotReplaceTheOutgoingPicture() throws {
        let (canvas, scene) = start()
        var changed = scene
        _ = changed.apply(update(2, rect: CGRect(x: 0, y: 0, width: 200, height: 200)), arrival: 1.0 / 30)
        canvas.layOutLatest(changed, status: .connected)
        canvas.render(changed, status: .connected, at: 1.0 / 30)
        for tick in 5...31 { canvas.refresh(at: Double(tick) / 120) }
        assertColor(try pixel(canvas, x: 300), red: 128, blue: 128)
    }

    func testZoomingOutDissolvesFromTheZoomedPicture() throws {
        let (canvas, initial) = start()
        var scene = initial
        _ = scene.apply(update(2, rect: CGRect(x: 0, y: 0, width: 200, height: 200)), arrival: 1.0 / 30)
        for tick in 4...48 { canvas.render(scene, status: .connected, at: Double(tick) / 120) }
        var out = update(3, rect: CGRect(origin: .zero, size: size))
        out.time = 0.5
        _ = scene.apply(out, arrival: 0.5)
        for tick in 60...87 { canvas.render(scene, status: .connected, at: Double(tick) / 120) }
        assertColor(try pixel(canvas, x: 300), red: 128, blue: 128)
    }

    func testPausedAndAnotherDocumentCancelAnActiveDissolve() throws {
        for paused in [true, false] {
            let (canvas, scene) = start()
            var changed = scene
            _ = changed.apply(update(2, rect: CGRect(x: 0, y: 0, width: 200, height: 200)), arrival: 1.0 / 30)
            canvas.render(changed, status: .connected, at: 1.0 / 30)
            for tick in 5...24 { canvas.refresh(at: Double(tick) / 120) }
            var cut = update(3, rect: CGRect(x: 0, y: 0, width: 200, height: 200))
            if paused {
                cut.frame = PresentFrame(view: PresentedView(screen: .paused), session: nil, pages: [])
            } else if var frame = cut.frame, case .page(var page) = frame.view.screen {
                page.documentID = UUID()
                frame.view.screen = .page(page)
                cut.frame = frame
            }
            _ = changed.apply(cut, arrival: 0.21)
            canvas.render(changed, status: .connected, at: 0.21)
            assertColor(try pixel(canvas, x: 300), red: paused ? 0 : 255, blue: 0)
            XCTAssertFalse(canvas.isRefreshing)
        }
    }

    func testFastPinchReversalsFinishOneBoundedDissolveAndNeverGoBlank() throws {
        let (canvas, initial) = start()
        var scene = initial
        let layerCount = canvas.layer?.sublayers?.count ?? 0
        for tick in 1...96 {
            let now = Double(tick) / 120
            if tick <= 24, tick.isMultiple(of: 4) {
                let seq = UInt64(tick / 4 + 1)
                let scale = tick < 16 ? 2.8 : 1.0
                _ = scene.apply(update(seq, rect: CGRect(x: 0, y: 0, width: 400 / scale, height: 400 / scale)), arrival: now)
                canvas.render(scene, status: .connected, at: now)
            }
            canvas.refresh(at: now)
            let color = try pixel(canvas, x: 300)
            XCTAssertGreaterThan(color.red + color.blue, 245, "no blank frame in a 200 ms pinch/reversal")
            if tick == 24 { assertColor(color, red: 68, blue: 187) }
            XCTAssertLessThanOrEqual(canvas.layer?.sublayers?.count ?? 0, layerCount + 1, "one outgoing picture per burst")
            if [16, 24, 32, 48].contains(tick), let image = canvas.snapshotImage() {
                let attachment = XCTAttachment(image: NSImage(cgImage: image, size: size))
                attachment.name = "fast-pinch-\(tick)-of-120-seconds"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            if tick >= 48 {
                assertColor(color, red: 0, blue: 255)
                XCTAssertFalse(canvas.isRefreshing, "the fade finishes even when sudden samples reverse it")
            }
        }
    }

    func testContinuousFullRangePinchesUseOneFadingPictureAndNeverBlankThePaper() throws {
        func sweep(_ from: Double, _ to: Double, steps: Int) -> [Double] {
            (0...steps).map { from * pow(to / from, Double($0) / Double(steps)) }
        }
        let gestures = [sweep(20, 0.1, steps: 24), sweep(0.1, 20, steps: 24),
                        sweep(0.1, 20, steps: 12) + sweep(20, 0.1, steps: 12).dropFirst()]
        for scales in gestures {
            let canvas = PresentCanvasView(frame: CGRect(origin: .zero, size: size))
            canvas.scaleOverride = 1
            canvas.showsStatusDot = false
            canvas.smoothsMotion = true
            var scene = PresentScene()
            scene.linkOpened()
            let baseLayers = Set((canvas.layer?.sublayers ?? []).map(ObjectIdentifier.init))
            // Retain the layers so a replacement cannot reuse the old object's address.
            var outgoing: [CALayer] = []
            var opacity: Float = 1
            for tick in 0...156 {
                let now = Double(tick) / 120
                if tick.isMultiple(of: 4), tick / 4 < scales.count {
                    let index = tick / 4
                    let extent = 400 / scales[index]
                    let rect = CGRect(x: 200 - extent / 2, y: 200 - extent / 2, width: extent, height: extent)
                    _ = scene.apply(update(UInt64(index + 1), rect: rect), arrival: now)
                    canvas.render(scene, status: .connected, at: now)
                }
                canvas.refresh(at: now)
                let extra = (canvas.layer?.sublayers ?? []).filter { !baseLayers.contains(ObjectIdentifier($0)) }
                XCTAssertLessThanOrEqual(extra.count, 1, "do not stack outgoing pictures")
                if let layer = extra.first {
                    if !outgoing.contains(where: { $0 === layer }) { outgoing.append(layer) }
                    XCTAssertLessThanOrEqual(layer.opacity, opacity, "no fade restart or flicker on reversal")
                    XCTAssertGreaterThan(layer.opacity, 0)
                    opacity = layer.opacity
                    XCTAssertLessThan(now, 0.4, "keep the original 0.25 s deadline")
                }
                // The paper centre stays visible throughout even at the 0.1x limit.
                let color = try pixel(canvas, x: 200, y: 200)
                XCTAssertGreaterThan(color.red + color.blue, 245, "no blank paper during a full-range pinch")
                if tick >= 112 {
                    XCTAssertTrue(extra.isEmpty)
                    XCTAssertFalse(canvas.isRefreshing)
                }
            }
            XCTAssertEqual(outgoing.count, 1, "one dissolve for the entire 0.8 s gesture burst")
            let control = PresentCanvasView(frame: CGRect(origin: .zero, size: size))
            control.scaleOverride = 1
            control.showsStatusDot = false
            control.render(scene, status: .connected, at: 1.3)
            for x in [150, 199, 201, 250] {
                let expected = try pixel(control, x: x, y: 200)
                assertColor(try pixel(canvas, x: x, y: 200), red: expected.red, blue: expected.blue)
            }
        }
    }

    func testCPUAndGPURecordTheDissolveWithoutChangingFrameCountOrTimestamps() async throws {
        for gpu in [false, true] {
            let control = try await recording(gpu: gpu, smooth: false)
            let dissolved = try await recording(gpu: gpu, smooth: true)
            XCTAssertEqual(control.count, 30)
            XCTAssertEqual(dissolved.count, 30)
            for (index, pair) in zip(control, dissolved).enumerated() {
                XCTAssertEqual(pair.0.time, Double(index) / 30, accuracy: 0.0001)
                XCTAssertEqual(pair.1.time, pair.0.time, accuracy: 0.0001)
            }
            // Frame 8 is 0.13333 s into the 0.25 s dissolve: 53.3% new red, 46.7% old blue. H.264's colour
            // conversion does not preserve saturated RGB endpoints, so measure those independently in the control.
            let expectedRed = Double(control[0].red) * 7 / 15 + Double(control[8].red) * 8 / 15
            let expectedBlue = Double(control[0].blue) * 7 / 15 + Double(control[8].blue) * 8 / 15
            XCTAssertEqual(Double(dissolved[8].red), expectedRed, accuracy: 8, "\(gpu ? "GPU" : "CPU") encoded midpoint")
            XCTAssertEqual(Double(dissolved[8].blue), expectedBlue, accuracy: 8)
            XCTAssertGreaterThan(control[8].red - control[0].red, 200)
            XCTAssertGreaterThan(control[0].blue - control[8].blue, 200)
            print("EP203 \(gpu ? "GPU" : "CPU"): control=\(control.count) frames, dissolve=\(dissolved.count) frames; midpoint RGB red=\(dissolved[8].red) blue=\(dissolved[8].blue)")
        }
    }

    private struct RecordedPixel { let time: Double; let red: Int; let blue: Int }

    private func recording(gpu: Bool, smooth: Bool) async throws -> [RecordedPixel] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ep203-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("\(gpu ? "gpu" : "cpu")-\(smooth ? "dissolve" : "control").mp4")
        var settings = LessonSegmentWriter.Settings()
        settings.width = 400
        settings.height = 400
        let writer = try LessonSegmentWriter(url: url, settings: settings)
        try writer.start(at: .zero)
        let (canvas, initial) = start()
        canvas.smoothsMotion = smooth
        var scene = initial
        let renderer = gpu ? try XCTUnwrap(PresentFrameRenderer(layer: try XCTUnwrap(canvas.layer), width: 400, height: 400)) : nil
        for tick in 0..<30 {
            let time = CMTime(value: Int64(tick), timescale: 30)
            if tick == 1 { _ = scene.apply(update(2, rect: CGRect(x: 0, y: 0, width: 200, height: 200)), arrival: time.seconds) }
            canvas.render(scene, status: .connected, at: time.seconds)
            let buffer = try XCTUnwrap(writer.makePixelBuffer())
            if let renderer {
                XCTAssertTrue(renderer.drawAndWait(into: buffer))
            } else {
                CVPixelBufferLockBaseAddress(buffer, [])
                let context = try XCTUnwrap(CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: 400, height: 400,
                    bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
                canvas.draw(into: context, scale: 1)
                CVPixelBufferUnlockBaseAddress(buffer, [])
            }
            let deadline = Date().addingTimeInterval(2)
            var appended = writer.appendVideo(buffer, at: time)
            while !appended, Date() < deadline {
                try await Task.sleep(for: .milliseconds(2))
                appended = writer.appendVideo(buffer, at: time)
            }
            XCTAssertTrue(appended, "frame \(tick) appended once")
        }
        let finished = await writer.finish(at: CMTime(value: 1, timescale: 1))
        XCTAssertTrue(finished)
        let attachment = XCTAttachment(contentsOfFile: url)
        attachment.lifetime = .keepAlways
        add(attachment)
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var frames: [RecordedPixel] = []
        while let sample = output.copyNextSampleBuffer() {
            let buffer = try XCTUnwrap(CMSampleBufferGetImageBuffer(sample))
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let offset = 100 * CVPixelBufferGetBytesPerRow(buffer) + 300 * 4
            frames.append(RecordedPixel(time: CMSampleBufferGetPresentationTimeStamp(sample).seconds,
                                        red: Int(bytes[offset + 2]), blue: Int(bytes[offset])))
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        }
        XCTAssertEqual(reader.status, .completed)
        return frames
    }

    private func start() -> (PresentCanvasView, PresentScene) {
        let canvas = PresentCanvasView(frame: CGRect(origin: .zero, size: size))
        canvas.scaleOverride = 1
        canvas.showsStatusDot = false
        canvas.smoothsMotion = true
        var scene = PresentScene()
        scene.linkOpened()
        _ = scene.apply(update(1, rect: CGRect(origin: .zero, size: size)), arrival: 0)
        canvas.render(scene, status: .connected, at: 0)
        return (canvas, scene)
    }

    private func update(_ seq: UInt64, rect: CGRect) -> PresentUpdate {
        var result = PresentUpdate(seq: seq)
        result.reset = seq == 1
        result.time = Double(seq - 1) / 30
        result.frame = PresentFrame(view: PresentedView(screen: .page(.init(
            documentID: document, framing: "presenterPage", focusedPageIndex: 0, visibleRect: rect, margin: 0,
            pages: [.init(pageIndex: 0, frame: CGRect(origin: .zero, size: size), inkRevision: 0)],
            liveStrokes: [], laser: nil, laserTrail: []))), session: session,
            pages: [.init(pageIndex: 0, asset: paper.hash, size: size)])
        if seq == 1 { result.assets = [paper] }
        return result
    }

    private func pixel(_ canvas: PresentCanvasView, x: Int, y: Int = 100) throws -> (red: Int, blue: Int) {
        let image = try XCTUnwrap(canvas.snapshotImage())
        var bytes = [UInt8](repeating: 0, count: 400 * 400 * 4)
        let context = try XCTUnwrap(CGContext(data: &bytes, width: 400, height: 400, bitsPerComponent: 8,
                                             bytesPerRow: 1600, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(origin: .zero, size: size))
        let offset = (y * 400 + x) * 4
        return (Int(bytes[offset]), Int(bytes[offset + 2]))
    }

    private func assertColor(_ color: (red: Int, blue: Int), red: Int, blue: Int, line: UInt = #line) {
        XCTAssertEqual(color.red, red, accuracy: 4, line: line)
        XCTAssertEqual(color.blue, blue, accuracy: 4, line: line)
    }

    private static func paper() -> Data {
        let bytes = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 400, height: 400)
        let context = CGContext(consumer: CGDataConsumer(data: bytes)!, mediaBox: &box, nil)!
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 200, height: 400))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 200, y: 0, width: 200, height: 400))
        context.endPDFPage()
        context.closePDF()
        return bytes as Data
    }
}
