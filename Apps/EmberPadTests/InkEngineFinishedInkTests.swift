#if DEBUG
import EmberSyncKit
import Metal
import PDFKit
import PencilKit
import XCTest
@testable import EmberPad

/// EP227 stage 1: finished ink drawn by the engine, beside PencilKit's, on every kind of ink the app saves
/// (`InkEngineSampleSet`). Each sample is held to the pass mark on its own, so a fault in one kind of ink cannot hide in a
/// page of good ones, and every patch of ink PencilKit draws must be there, with none added.
@MainActor
final class InkEngineFinishedInkTests: XCTestCase {
    private static var made: [InkEngineSampleSet.Sample]?

    private func samples() throws -> [InkEngineSampleSet.Sample] {
        if let made = Self.made { return made }
        let canvas = try InkEngineEraserCanvas()
        defer { canvas.close() }
        let samples = try InkEngineSampleSet(erasing: canvas).samples
        XCTAssertGreaterThanOrEqual(samples.count, 70)
        XCTAssertGreaterThan(samples.flatMap { $0.drawing.strokes }.filter { $0.mask != nil }.count, 50, "ink with masks")
        Self.made = samples
        return samples
    }

    // MARK: The look, sample by sample

    func testTheEngineDrawsEverySampleAsPencilKitDoes() throws {
        let renderer = try InkEngineRenderer()
        try judge("engine", samples()) { sample, scale in
            InkEngineLook.enginePixels(Array(sample.drawing.strokes), rect: sample.rect, scale: scale, renderer: renderer)?.pixels
        }
    }

    /// The finished PDF, drawn as a reader shows it at 200% and 400%.
    func testAnExportedPageLooksAsPencilKitDrawsIt() throws {
        try judge("export", samples()) { sample, scale in
            XCTAssertNotNil(FlattenedExport.engineInk(sample.drawing, page: sample.rect), "\(sample.name) is the engine's to draw")
            return try self.exported(sample.drawing, sample.rect, newInk: true, scale: scale)
        }
    }

    /// Highlights PencilKit recorded itself, crossing each other, tapped and crossing pen ink, in a finished PDF.
    func testHighlightsWrittenInOneGoExportAsPencilKitDrawsThem() throws {
        let canvas = try InkEngineEraserCanvas()
        defer { canvas.close() }
        let across = [CGPoint(x: 30, y: 60), CGPoint(x: 170, y: 62)], down = [CGPoint(x: 80, y: 20), CGPoint(x: 82, y: 120)]
        let tap = [CGPoint(x: 220, y: 40), CGPoint(x: 221, y: 40)], loop = (0...8).map { CGPoint(x: 250 + 30 * sin(CGFloat($0) * 1.57), y: 90 + 30 * cos(CGFloat($0) * 0.79)) }
        var found: [InkEngineSampleSet.Sample] = []
        for width in Theme.highlighterWidths {
            let tool = PKInkingTool(.marker, color: UIColor.emberHighlighterYellow.withAlphaComponent(Theme.highlighterDefaultOpacity), width: width)
            var written = try canvas.write([across, down, tap, loop], with: tool)
            XCTAssertEqual(written.strokes.count, 4)
            found.append(.init(name: "written highlights \(width)", drawing: written, rect: CGRect(x: 0, y: 0, width: 320, height: 150)))
            // Pen ink written between them keeps them from joining.
            let pen = InkEngineSynthetic.penStroke((0...60).map { CGPoint(x: 20 + CGFloat($0) * 2.5, y: 90) }, width: 4, date: Date())
            written.strokes.insert(pen, at: 1)
            found.append(.init(name: "written highlights \(width), pen between", drawing: written, rect: CGRect(x: 0, y: 0, width: 320, height: 150)))
        }
        try judge("export", found) { sample, scale in try self.exported(sample.drawing, sample.rect, newInk: true, scale: scale) }
    }

    /// A nib whose azimuth steps from pi to minus pi turns the short way, as PencilKit draws it: the long way round pinched
    /// the line on the left of every loop, too little to fail the look of a whole sample.
    func testANibTurningPastTheHalfCircleDoesNotPinchTheLine() throws {
        let points = [3.0, 3.1, -3.1, -3.0, -2.9].enumerated().map { n, azimuth in
            PKStrokePoint(location: CGPoint(x: 20, y: 10 + CGFloat(n) * 4), timeOffset: Double(n) * 0.01, size: CGSize(width: 4, height: 4),
                          opacity: 1, force: 1, azimuth: azimuth, altitude: 1)
        }
        let stroke = PKStroke(ink: PKInk(.fountainPen, color: .black), path: PKStrokePath(controlPoints: points, creationDate: Date(timeIntervalSince1970: 0)))
        let samples = InkEngineStroke.samples(stroke)
        XCTAssertGreaterThan(samples.count, 20)
        for sample in samples { XCTAssertGreaterThan(abs(cos(sample.azimuth)), 0.95, "the nib spins at \(sample.location)") }
        XCTAssertEqual(try XCTUnwrap(samples.last).location.y, 26, accuracy: 0.1, "the stroke ends short")

        let rect = CGRect(x: 10, y: 5, width: 20, height: 26)
        for scale in [2, 4] as [CGFloat] {
            let look = InkEngineLook.compare(try exported(PKDrawing(strokes: [stroke]), rect, newInk: true, scale: scale), InkEngineLook.pencilKitPixels([stroke], rect: rect, scale: scale))
            XCTAssertLessThanOrEqual(look.share, 0.01, "at \(scale)x")
        }
    }

    /// A shape's straight side is straight in the PDF right up to its rounded corner. The curve that rounds the corner once
    /// bent a rectangle's, triangle's, hexagon's and arrow's sides by up to a tenth of a point.
    func testAShapesStraightSidesStayStraight() throws {
        let canvas = try InkEngineEraserCanvas()
        defer { canvas.close() }
        let strokes = try InkEngineSampleSet(erasing: canvas).shapes(fill: false)
        var sides = 0
        for (number, stroke) in strokes.enumerated() {
            for side in Self.straightSides(stroke) {
                sides += 1
                XCTAssertLessThanOrEqual(side.stray, 0.02, "stroke \(number), a side \(side.length) points long")
            }
        }
        // Four of the rectangle, three of the triangle, six of the hexagon, the line, and the arrow's shaft and barbs.
        XCTAssertGreaterThanOrEqual(sides, 15)
    }

    /// The check for missing ink notices any one stroke gone from a page, down to a dot.
    func testOneMissingStrokeIsNoticed() throws {
        for name in ["pen thick 000000", "highlighter thin FFFF82", "shapes, filled 000000"] {
            let sample = try XCTUnwrap(samples().first { $0.name == name }), strokes = Array(sample.drawing.strokes)
            func pixels(_ strokes: [PKStroke]) -> [UInt8] { InkEngineLook.pencilKitPixels(strokes, rect: sample.rect, scale: 2) }
            let whole = pixels(strokes)
            for n in strokes.indices {
                var fewer = strokes
                fewer.remove(at: n)
                let patches = Self.patches(pixels(fewer), whole, width: Int(sample.rect.width * 2), side: 12)
                XCTAssertGreaterThan(patches.missing, 0, "\(name) without stroke \(n)")
            }
        }
    }

    // MARK: What the engine leaves to PencilKit

    /// A page holding ink the engine does not know is drawn by PencilKit whole, pixel for pixel as with the switch off.
    func testAPageWithInkTheEngineDoesNotKnowIsPencilKitsWhole() throws {
        let page = CGRect(x: 0, y: 0, width: 240, height: 120), date = Date()
        let known = InkEngineSynthetic.penStroke((0...60).map { CGPoint(x: 20 + CGFloat($0) * 3, y: 30 + 8 * sin(CGFloat($0) * 0.3)) }, width: 4, date: date)
        func stroke(_ type: PKInk.InkType, _ transform: CGAffineTransform = .identity) -> PKStroke {
            let points = (0...20).map { PKStrokePoint(location: CGPoint(x: 20 + CGFloat($0) * 8, y: 80), timeOffset: Double($0) / 100, size: CGSize(width: 6, height: 6), opacity: 1, force: 1, azimuth: 0.6, altitude: 1) }
            return PKStroke(ink: PKInk(type, color: .black), path: PKStrokePath(controlPoints: points, creationDate: date), transform: transform)
        }
        XCTAssertNotNil(FlattenedExport.engineInk(PKDrawing(strokes: [known, stroke(.pen), stroke(.monoline), stroke(.marker)]), page: page))
        let unknown = [("pencil", stroke(.pencil)), ("crayon", stroke(.crayon)), ("watercolour", stroke(.watercolor)),
                       ("a point moved", InkEngineFinishedInkTests.dot(.fountainPen, 1, CGAffineTransform(translationX: 9, y: 9))),
                       ("a pen's dot on one spot", InkEngineFinishedInkTests.dot(.pen, 3)),
                       ("stretched", stroke(.pen, CGAffineTransform(scaleX: 1.2, y: 0.8))),
                       ("mirrored", stroke(.fountainPen, CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 220, ty: 0)))]
        for (name, stroke) in unknown {
            let drawing = PKDrawing(strokes: [known, stroke])
            XCTAssertNil(FlattenedExport.engineInk(drawing, page: page), name)
            let new = try exported(drawing, page, newInk: true, scale: 2)
            XCTAssertTrue(new == (try exported(drawing, page, newInk: false, scale: 2)), name)
            XCTAssertTrue(new.contains { $0 < 100 }, name)
        }
        // The grainy fountain pen a PencilKit canvas records, which the app rewrites as it saves.
        let canvas = try InkEngineEraserCanvas()
        defer { canvas.close() }
        let grainy = try canvas.write([[CGPoint(x: 20, y: 60), CGPoint(x: 200, y: 70)]], with: PKInkingTool(.fountainPen, color: .black, width: 4))
        if grainy.strokes.first?.ink.requiredContentVersion == .version2 { XCTAssertNil(FlattenedExport.engineInk(grainy, page: page)) }
    }

    /// A highlighter picture that cannot be made sends the whole page to PencilKit; nothing is quietly left out.
    func testAPictureThatCannotBeMadeLeavesThePageToPencilKit() throws {
        let sample = try XCTUnwrap(samples().first { $0.name.contains("over and under pen") })
        XCTAssertNil(InkEngineExport(sample.drawing, page: sample.rect, scale: 3) { _, _, _ in nil })
        let blank = InkEngineExport(sample.drawing, page: sample.rect.offsetBy(dx: 5000, dy: 0), scale: 3) { _, _, _ in nil }
        XCTAssertEqual(blank?.items.count, 0, "ink off the page needs no picture")
    }

    /// Without its shaders the engine is no engine at all, rather than one that leaves ink out.
    func testARendererWithoutItsShadersFails() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let other = try device.makeLibrary(source: "#include <metal_stdlib>\nvertex float4 other() { return 0; }", options: nil)
        XCTAssertThrowsError(try InkEngineRenderer(library: other))
    }

    /// EP232: no pixel is lost where two pieces of a stroke meet. Each piece leaves such a pixel to the nearer one; when two
    /// placed it differently, by a rounding, each could leave it to the other. Which pixels fell out changed with the
    /// picture's corner, so the same ink drawn from two corners shows them.
    func testInkHasNoPinholesWherePiecesMeet() throws {
        let renderer = try InkEngineRenderer()
        let strokes = InkEngineSynthetic.page(strokes: 1600).filter { $0.ink.inkType != .marker }.map { InkEngineStroke($0) }
        let width = 900, height = 700, shift = 37
        for (scale, corner) in [(1.4, CGPoint(x: 30, y: 20)), (2, CGPoint(x: 400, y: 620)), (7.37, CGPoint(x: 2454, y: 3774))] as [(CGFloat, CGPoint)] {
            /// The ink in the same `width` by `height` pixels, drawn as part of a picture that starts `by` pixels further out.
            func alpha(startingOut by: Int) throws -> [UInt8] {
                let view = InkEngineRenderer.View(origin: CGPoint(x: (corner.x - CGFloat(by)) / scale, y: (corner.y - CGFloat(by)) / scale), scale: scale,
                                                  pixels: CGSize(width: width + by, height: height + by))
                let pixels = try XCTUnwrap(renderer.image(strokes, view: view)).pixels
                return (0..<height).flatMap { y in (0..<width).map { x in pixels[((y + by) * (width + by) + x + by) * 4 + 3] } }
            }
            let one = try alpha(startingOut: 0), two = try alpha(startingOut: shift)
            XCTAssertGreaterThan(one.lazy.filter { $0 > 200 }.count, 5000, "the picture at \(scale) shows ink")
            let lost = zip(one, two).lazy.filter { abs(Int($0) - Int($1)) > 2 }.count
            XCTAssertEqual(lost, 0, "\(lost) pixels at \(scale) have ink in one picture and not in the other")
        }
    }

    /// The shaders the app carries draw what their source draws, pixel for pixel.
    func testThePrebuiltShadersDrawWhatTheirSourceDraws() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Shaders/InkEngine.metal")
        guard let text = try? String(contentsOf: source, encoding: .utf8) else { throw XCTSkip("the shader's source is on the Mac only") }
        let options = MTLCompileOptions()
        options.preprocessorMacros = ["READS_TILE": NSNumber(value: InkEngineRenderer.tileMemoryCanBeRead ? 1 : 0)]
        options.languageVersion = .version2_4
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let fresh = try InkEngineRenderer(device: device, library: device.makeLibrary(source: text, options: options))
        let carried = try InkEngineRenderer(device: device)
        for sample in try samples().filter({ ["erased, every kind", "a page of writing"].contains($0.name) }) {
            let strokes = Array(sample.drawing.strokes)
            let one = try XCTUnwrap(InkEngineLook.enginePixels(strokes, rect: sample.rect, scale: 2, renderer: fresh)).pixels
            let two = try XCTUnwrap(InkEngineLook.enginePixels(strokes, rect: sample.rect, scale: 2, renderer: carried)).pixels
            XCTAssertTrue(one == two, "run scripts/build-ink-shaders.sh: \(sample.name)")
        }
    }

    // MARK: The switch and the exports behind it

    func testNewInkIsOffUntilSwitchedOn() throws {
        let name = "InkEngineFinishedInkTests", defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.removePersistentDomain(forName: name)
        XCTAssertFalse(NewInkSetting.isOn(defaults))
        defaults.set(true, forKey: NewInkSetting.defaultsKey)
        XCTAssertTrue(NewInkSetting.isOn(defaults))
        XCTAssertEqual(NewInkSetting.menuTitle, "New ink (beta)")
    }

    /// Share follows the switch: off, a page of pen ink is a picture, as it always was; on, it is outlines and no picture.
    /// Neither writes to the library.
    func testShareAndBackupFollowTheSwitch() async throws {
        let before = UserDefaults.standard.object(forKey: NewInkSetting.defaultsKey)
        defer { UserDefaults.standard.set(before, forKey: NewInkSetting.defaultsKey) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root); FlattenedExport.discardAll() }
        let page = CGSize(width: 420, height: 460), source = paper(page)
        let store = try LibraryStore(root: root.appendingPathComponent("Library"))
        let publication = try Publication(subject: "Synthetic Subject", classTag: nil, paperKey: PaperKey(rawValue: "synthetic-paper"), role: .student,
                                          title: "Synthetic")
        let entry = try ManifestEntry(source: SourcePath(classFolder: "Synthetic Class", relativePath: "synthetic.pdf"), sha256: ContentHash.digest(source),
                                      size: Int64(source.count), modifiedAt: Date(), publication: publication)
        let record = try await store.importPDF(data: source, entry: entry, pageCount: 1)
        let library = LibraryController(store: store, inbox: root.appendingPathComponent("Inbox"))
        let manifest = try await store.pageManifest(documentID: record.id)
        let pen = try XCTUnwrap(samples().first { $0.name == "pen thick 000000" }).drawing.dataRepresentation()
        var mixed = try PKDrawing(data: pen)
        mixed.strokes.append(PKStroke(ink: PKInk(.pencil, color: .black), path: mixed.strokes[0].path))
        let pencil = mixed.dataRepresentation()
        try await store.saveDrawing(pen, documentID: record.id, page: 0, hasInk: true)

        var shared: [Bool: Data] = [:], backedUp: [Bool: Data] = [:], unknown: [Bool: Data] = [:]
        for on in [false, true] {
            UserDefaults.standard.set(on, forKey: NewInkSetting.defaultsKey)
            let url = try await library.exportFlattenedPDF(record.id)
            shared[on] = try Data(contentsOf: url)
            let flatten = FlattenedExport.backupRenderer(store: store)
            backedUp[on] = try await flatten(record, manifest, [0: pen])
            unknown[on] = try await flatten(record, manifest, [0: pencil])
        }
        for (name, made) in [("share", shared), ("backup", backedUp)] {
            XCTAssertTrue(holdsPicture(try XCTUnwrap(made[false])), "\(name), off: PencilKit's picture")
            XCTAssertFalse(holdsPicture(try XCTUnwrap(made[true])), "\(name), on: outlines")
        }
        // Ink the engine cannot draw reaches the backup as PencilKit's picture, not as a gap.
        XCTAssertTrue(holdsPicture(try XCTUnwrap(unknown[true])))
        let size = CGRect(origin: .zero, size: page)
        let fallback = try pixels(try XCTUnwrap(unknown[true]), size, 2)
        XCTAssertTrue(fallback == (try pixels(try XCTUnwrap(unknown[false]), size, 2)))
        XCTAssertTrue(fallback.contains { $0 < 240 })
        let saved = try await store.drawing(documentID: record.id, page: 0)
        XCTAssertEqual(saved, pen, "an export never writes a drawing")
    }

    /// Exports and engine pictures made at once on several threads, as a backup and a share can be, come out as one alone.
    func testExportsOffTheMainThreadDoNotDisturbEachOther() async throws {
        let sample = try XCTUnwrap(samples().first { $0.name == "erased, every kind" })
        let data = sample.drawing.dataRepresentation(), rect = sample.rect
        let alone = try exported(sample.drawing, rect, newInk: true, scale: 2)
        let drawn = try XCTUnwrap(InkEngineLook.enginePixels(Array(sample.drawing.strokes), rect: rect, scale: 2, renderer: InkEngineRenderer())).pixels
        let same = try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    let drawing = try PKDrawing(data: data)
                    let picture = try InkEngineLook.enginePixels(Array(drawing.strokes), rect: rect, scale: 2, renderer: InkEngineRenderer())?.pixels
                    return try Self.export(drawing, rect, newInk: true, scale: 2) == alone && picture == drawn
                }
            }
            return try await group.reduce(true) { $0 && $1 }
        }
        XCTAssertTrue(same)
    }

    // MARK: Helpers

    /// A dot of `count` points on one spot.
    private static func dot(_ type: PKInk.InkType, _ count: Int, _ transform: CGAffineTransform = .identity) -> PKStroke {
        let points = (0..<count).map { PKStrokePoint(location: CGPoint(x: 60, y: 90), timeOffset: Double($0) / 100, size: CGSize(width: 8, height: 8), opacity: 1, force: 1, azimuth: 0.6, altitude: 1) }
        return PKStroke(ink: PKInk(type, color: .black), path: PKStrokePath(controlPoints: points, creationDate: Date()), transform: transform)
    }

    /// Compares `draw`'s picture of each sample with PencilKit's at 2 and 4 pixels a point and prints each one's figures.
    private func judge(_ what: String, _ samples: [InkEngineSampleSet.Sample],
                       _ draw: (InkEngineSampleSet.Sample, CGFloat) throws -> [UInt8]?) throws {
        // Drawn one after another and compared several at once, which is most of the work.
        var results: [Look?] = []
        for batch in stride(from: 0, to: samples.count, by: 12).map({ samples[$0..<min($0 + 12, samples.count)] }) {
            var pairs: [Pair] = []
            for sample in batch { for scale in [2, 4] as [CGFloat] {
                try autoreleasepool {
                    pairs.append(Pair(drawn: try XCTUnwrap(draw(sample, scale), sample.name),
                                      pencilKit: InkEngineLook.pencilKitPixels(Array(sample.drawing.strokes), rect: sample.rect, scale: scale),
                                      width: Int((sample.rect.width * scale).rounded()), side: Int(6 * scale)))
                }
            } }
            results += Self.looks(pairs)
        }
        for (n, sample) in samples.enumerated() {
            var line = "EP227 look, \(what): \(sample.name)"
            for (k, scale) in [2, 4].enumerated() {
                let look = try XCTUnwrap(results[n * 2 + k])
                line += String(format: "  @%d %.2f%%", scale, look.result.share * 100)
                XCTAssertGreaterThan(look.result.inkedPixels, 100, sample.name)
                XCTAssertLessThanOrEqual(look.result.share, InkEnginePassMarks.lookShare, "\(sample.name) at \(scale): \(look.result)")
                XCTAssertEqual(look.missing, 0, "\(sample.name) at \(scale): ink missing")
                XCTAssertEqual(look.extra, 0, "\(sample.name) at \(scale): ink added")
            }
            print(line)
        }
    }

    private struct Pair { var drawn: [UInt8], pencilKit: [UInt8], width: Int, side: Int }
    private struct Look { var result: InkEngineLookResult, missing: Int, extra: Int }

    nonisolated private static func looks(_ pairs: [Pair]) -> [Look?] {
        var looks = [Look?](repeating: nil, count: pairs.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: pairs.count) { n in
            let pair = pairs[n], result = InkEngineLook.compare(pair.drawn, pair.pencilKit)
            let (missing, extra) = patches(pair.drawn, pair.pencilKit, width: pair.width, side: pair.side)
            lock.withLock { looks[n] = Look(result: result, missing: missing, extra: extra) }
        }
        return looks
    }

    /// Squares of the page, `side` pixels each way, where one picture has less than a quarter of the other's ink: a missing or an
    /// added stroke, even a dot, however full the page. A square with only a trace of ink says nothing.
    nonisolated private static func patches(_ drawn: [UInt8], _ pencilKit: [UInt8], width: Int, side: Int) -> (missing: Int, extra: Int) {
        let across = (width + side - 1) / side, height = drawn.count / 4 / width, down = (height + side - 1) / side
        func ink(_ pixels: [UInt8]) -> [Int] {
            var sums = [Int](repeating: 0, count: across * down)
            var i = 0
            while i < pixels.count {
                if i % InkEngineLook.blankRun == 0, InkEngineLook.isBlank(pixels, at: i) { i += InkEngineLook.blankRun; continue }
                let x = i / 4 % width, y = i / 4 / width
                sums[y / side * across + x / side] += Int(pixels[i + 3]) - Int(min(pixels[i], pixels[i + 1], pixels[i + 2]))
                i += 4
            }
            return sums
        }
        // A highlight's soft edge may fall a little further one way than the other, so added ink must be a little more than a trace.
        let ours = ink(drawn), theirs = ink(pencilKit), trace = side * side * 255 * 3 / 200
        return (zip(ours, theirs).filter { $1 > trace && $0 * 4 < $1 }.count, zip(ours, theirs).filter { $0 > trace * 2 && $1 * 4 < $0 }.count)
    }

    /// The straight sides `stroke`'s own samples show, over 5 points long, and how far the outline strays there from half the
    /// pen's width off the middle.
    private static func straightSides(_ stroke: PKStroke) -> [(length: CGFloat, stray: CGFloat)] {
        let samples = InkEngineStroke.samples(stroke)
        var outline: [(CGPoint, CGPoint)] = [], at = CGPoint.zero
        func carry(_ point: (CGFloat) -> CGPoint) {
            for step in 1...16 {
                let next = point(CGFloat(step) / 16)
                outline.append((at, next))
                at = next
            }
        }
        InkEngineOutline.path(stroke).applyWithBlock { element in
            let p = element.pointee.points, from = at
            switch element.pointee.type {
            case .moveToPoint: at = p[0]
            case .addLineToPoint:
                let to = p[0]
                carry { t in CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t) }
            case .addCurveToPoint:
                let one = p[0], two = p[1], to = p[2]
                carry { t in
                    let u = 1 - t, a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t
                    return CGPoint(x: a * from.x + b * one.x + c * two.x + d * to.x, y: a * from.y + b * one.y + c * two.y + d * to.y)
                }
            default: break
            }
        }
        func heading(_ i: Int) -> CGFloat {
            atan2(samples[i + 1].location.y - samples[i].location.y, samples[i + 1].location.x - samples[i].location.x)
        }
        var sides: [(CGFloat, CGFloat)] = [], start = 0
        while start < samples.count - 1 {
            var end = start + 1
            while end + 1 < samples.count, abs(sin(heading(end) - heading(start))) < 0.004 { end += 1 }
            let a = samples[start].location, b = samples[end].location, length = hypot(b.x - a.x, b.y - a.y)
            if length > 5 {
                let x = (b.x - a.x) / length, y = (b.y - a.y) / length
                let half = InkEngineOutline.Nib(samples[(start + end) / 2], aspect: 1, transform: stroke.transform).long
                var stray: CGFloat = 0
                for (p, q) in outline {
                    let step = hypot(q.x - p.x, q.y - p.y)
                    guard step > 0, abs((q.x - p.x) * x + (q.y - p.y) * y) > 0.97 * step else { continue }
                    for r in [p, q] {
                        let along = (r.x - a.x) * x + (r.y - a.y) * y, off = abs(abs((r.x - a.x) * y - (r.y - a.y) * x) - half)
                        // Farther off is another side of the shape.
                        if along > 0.1, along < length - 0.1, off < 0.3 { stray = max(stray, off) }
                    }
                }
                sides.append((length, stray))
            }
            start = end
        }
        return sides
    }

    private func exported(_ drawing: PKDrawing, _ rect: CGRect, newInk: Bool, scale: CGFloat) throws -> [UInt8] {
        try Self.export(drawing, rect, newInk: newInk, scale: scale)
    }

    /// `drawing` on a blank page, exported, and the PDF's `rect` drawn at `scale` over white.
    nonisolated private static func export(_ drawing: PKDrawing, _ rect: CGRect, newInk: Bool, scale: CGFloat) throws -> [UInt8] {
        // Ink past the page's top or left edge is moved onto it; any other lies where it was written.
        let shift = CGPoint(x: max(0, -rect.minX), y: max(0, -rect.minY)), shown = rect.offsetBy(dx: shift.x, dy: shift.y)
        let placed = shift == .zero ? drawing : drawing.transformed(using: CGAffineTransform(translationX: shift.x, y: shift.y))
        let source = try XCTUnwrap(PDFDocument(data: paper(CGSize(width: shown.maxX, height: shown.maxY))))
        return try pixels(FlattenedExport.render(source: source, drawings: [0: placed.dataRepresentation()], title: "Sample", newInk: newInk), shown, scale)
    }

    nonisolated private static func paper(_ size: CGSize) -> Data {
        UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: size)).pdfData { $0.beginPage() }
    }
    private func paper(_ size: CGSize) -> Data { Self.paper(size) }
    private func pixels(_ pdf: Data, _ rect: CGRect, _ scale: CGFloat) throws -> [UInt8] { try Self.pixels(pdf, rect, scale) }

    nonisolated private static func pixels(_ pdf: Data, _ rect: CGRect, _ scale: CGFloat) throws -> [UInt8] {
        let provider = try XCTUnwrap(CGDataProvider(data: pdf as CFData)), page = try XCTUnwrap(CGPDFDocument(provider)?.page(at: 1))
        let width = Int((rect.width * scale).rounded()), height = Int((rect.height * scale).rounded())
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { raw in
            let context = try XCTUnwrap(CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -rect.minX, y: rect.maxY - page.getBoxRect(.mediaBox).height)
            context.drawPDFPage(page)
        }
        return pixels
    }

    private func holdsPicture(_ pdf: Data) -> Bool { pdf.range(of: Data("/Subtype /Image".utf8)) != nil }
}
#endif
