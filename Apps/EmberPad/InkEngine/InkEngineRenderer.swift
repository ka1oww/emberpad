import CoreGraphics
import Foundation
import Metal
import simd

/// The engine's Metal renderer (EP223, EP227). Each piece of a stroke is drawn as a small quad whose fragment shader
/// works out the exact distance to the piece, so the edge is sharp at any zoom and nothing is tessellated again when
/// the zoom changes. The shaders (`Shaders/InkEngine.metal`) are built ahead of time and carried in the app
/// (`builtInLibrary`).
///
/// A renderer keeps scratch textures from one picture to the next, so it belongs to one thread: work off the main thread
/// makes its own.
final class InkEngineRenderer {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pixelFormat: MTLPixelFormat
    private let inkPipeline: MTLRenderPipelineState
    private let pagePipeline: MTLRenderPipelineState
    private let markerPipeline: MTLRenderPipelineState
    private let markerResolvePipeline: MTLRenderPipelineState
    /// The same for a stroke with a mask.
    private let maskedInkPipeline: MTLRenderPipelineState
    private let maskedMarkerResolvePipeline: MTLRenderPipelineState
    /// Stands for a list with nothing in it.
    private let empty: MTLBuffer
    /// Where one highlighter stroke's ink adds up before it is laid on the page.
    private var gather: MTLTexture?
    private static let gatherFormat: MTLPixelFormat = .r16Float
    /// How that sum is read back. On the iPad, from tile memory, so a frame is one pass and the sum takes no memory. The
    /// Simulator's Metal cannot read tile memory: there each highlight is added up in a pass of its own. Both draw the
    /// same picture.
    let readsTileMemory: Bool
    static var tileMemoryCanBeRead: Bool {
        #if targetEnvironment(simulator)
        false
        #else
        true
        #endif
    }

    enum Failure: Error { case noDevice, noQueue, noMemory, noLibrary, noFunction(String) }

    init(device: MTLDevice? = MTLCreateSystemDefaultDevice(), pixelFormat: MTLPixelFormat = .bgra8Unorm,
         readsTileMemory: Bool = InkEngineRenderer.tileMemoryCanBeRead, library: MTLLibrary? = nil) throws {
        guard let device else { throw Failure.noDevice }
        guard let queue = device.makeCommandQueue() else { throw Failure.noQueue }
        self.device = device
        self.queue = queue
        self.pixelFormat = pixelFormat
        self.readsTileMemory = readsTileMemory
        guard let empty = device.makeBuffer(length: 64, options: .storageModeShared) else { throw Failure.noMemory }
        self.empty = empty
        let library = try library ?? Self.builtInLibrary(device)
        func pipeline(_ vertex: String, _ fragment: String, masked: Bool = false,
                      set: (MTLRenderPipelineColorAttachmentDescriptorArray) -> Void) throws -> MTLRenderPipelineState {
            let constants = MTLFunctionConstantValues()
            var isMasked = masked
            constants.setConstantValue(&isMasked, type: .bool, index: 0)
            guard let v = library.makeFunction(name: vertex) else { throw Failure.noFunction(vertex) }
            let f = try library.makeFunction(name: fragment, constantValues: constants)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = v
            descriptor.fragmentFunction = f
            let page = descriptor.colorAttachments[0]!
            page.pixelFormat = pixelFormat
            // Premultiplied "over".
            page.isBlendingEnabled = true
            page.sourceRGBBlendFactor = .one
            page.sourceAlphaBlendFactor = .one
            page.destinationRGBBlendFactor = .oneMinusSourceAlpha
            page.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            if readsTileMemory {
                descriptor.colorAttachments[1].pixelFormat = Self.gatherFormat
                descriptor.colorAttachments[1].writeMask = []
            }
            set(descriptor.colorAttachments)
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }
        inkPipeline = try pipeline("inkVertex", "inkFragment") { _ in }
        maskedInkPipeline = try pipeline("inkVertex", "inkFragment", masked: true) { _ in }
        pagePipeline = try pipeline("pageVertex", "pageFragment") { _ in }
        markerPipeline = try pipeline("inkVertex", "markerFragment") { attachments in
            if readsTileMemory {
                attachments[0].isBlendingEnabled = false
                attachments[0].writeMask = []
            }
            let gather = attachments[readsTileMemory ? 1 : 0]!
            gather.pixelFormat = Self.gatherFormat
            gather.writeMask = .all
            gather.isBlendingEnabled = true
            gather.sourceRGBBlendFactor = .one
            gather.destinationRGBBlendFactor = .one
        }
        func layMarker(_ attachments: MTLRenderPipelineColorAttachmentDescriptorArray) {
            if readsTileMemory {
                // The shader reads what is under the highlight and works out the pixel itself.
                attachments[0].isBlendingEnabled = false
                attachments[1].writeMask = .all
            } else {
                attachments[0].sourceRGBBlendFactor = .oneMinusDestinationAlpha
                attachments[0].destinationRGBBlendFactor = .source1Color
            }
        }
        markerResolvePipeline = try pipeline("markerResolveVertex", "markerResolveFragment", set: layMarker)
        maskedMarkerResolvePipeline = try pipeline("markerResolveVertex", "markerResolveFragment", masked: true, set: layMarker)
    }

    /// The shaders, built ahead of time by `scripts/build-ink-shaders.sh`.
    static func builtInLibrary(_ device: MTLDevice) throws -> MTLLibrary {
        #if targetEnvironment(simulator)
        let name = "InkEngine-iphonesimulator"
        #else
        let name = "InkEngine-iphoneos"
        #endif
        guard let url = Bundle.main.url(forResource: name, withExtension: "metallib") else { throw Failure.noLibrary }
        return try device.makeLibrary(URL: url)
    }

    // MARK: The page on the GPU

    /// A page's strokes as the GPU reads them, kept from frame to frame. Writing a stroke adds its pieces at the end,
    /// and an eraser sample sends only the stroke table and the cuts again, so neither costs more on a full page.
    final class Buffers {
        fileprivate(set) var revision = -1
        fileprivate var generation = -1
        fileprivate(set) var pieces: MTLBuffer
        fileprivate(set) var strokes: MTLBuffer
        fileprivate(set) var cuts: MTLBuffer
        /// Each stroke's first piece and count, as in the stroke table.
        fileprivate(set) var ranges: [(first: Int, count: Int)] = []
        /// The highlighter strokes' bounds, nil for every other stroke: each highlight is drawn on its own (see
        /// `encode`).
        fileprivate(set) var markers: [CGRect?] = []
        fileprivate(set) var pieceCount = 0
        /// The strokes that have a mask.
        fileprivate var masks: [Int: InkEngineMask] = [:]
        /// False once the GPU had no memory for some of the strokes: nothing is drawn from these buffers then, so ink is
        /// never left out unnoticed.
        fileprivate(set) var isWhole = true
        fileprivate var infos: [InkEngineStrokeInfo] = []
        fileprivate var cutStrokes: [Int] = []
        var bytes: Int { pieces.length + strokes.length + cuts.length }

        fileprivate init(empty: MTLBuffer) { pieces = empty; strokes = empty; cuts = empty }
    }

    /// `strokes` on the GPU, for a list drawn once (the stroke being written, an offscreen picture).
    func buffers(for strokes: [InkEngineStroke]) -> Buffers {
        let buffers = Buffers(empty: empty)
        append(strokes[...], to: buffers)
        send(cutsOf: strokes, at: strokes.indices.filter { !strokes[$0].cuts.isEmpty }, to: buffers)
        return buffers
    }

    /// `page` on the GPU: `known` brought up to date, or made afresh when strokes it holds are gone.
    func buffers(for page: InkEnginePage, updating known: Buffers?) -> Buffers {
        if let known, known.revision == page.revision { return known }
        let buffers: Buffers
        if let known, known.generation == page.generation, known.ranges.count <= page.strokes.count {
            buffers = known
        } else {
            buffers = Buffers(empty: empty)
        }
        append(page.strokes[buffers.ranges.count...], to: buffers)
        send(cutsOf: page.strokes, at: page.cutStrokes, to: buffers)
        buffers.revision = page.revision
        buffers.generation = page.generation
        return buffers
    }

    /// Adds `strokes`' pieces after the ones `buffers` holds. A frame the GPU is still drawing reads only those.
    private func append(_ strokes: ArraySlice<InkEngineStroke>, to buffers: Buffers) {
        guard !strokes.isEmpty else { return }
        let stride = MemoryLayout<InkEnginePiece>.stride
        let count = buffers.pieceCount + strokes.reduce(0) { $0 + $1.pieces.count }
        if buffers.pieces.length < count * stride {
            // Room to write on for a while, once a page has ink; a list drawn once is made to measure.
            let room = buffers.pieceCount > 0 ? count + count / 2 : count
            guard let grown = device.makeBuffer(length: max(room * stride, 64), options: .storageModeShared) else {
                buffers.isWhole = false
                return
            }
            grown.contents().copyMemory(from: buffers.pieces.contents(), byteCount: buffers.pieceCount * stride)
            buffers.pieces = grown
        }
        for stroke in strokes {
            let index = UInt32(buffers.ranges.count), first = buffers.pieceCount
            var pieces = stroke.pieces
            if let named = pieces.first?.stroke, named != index { for i in pieces.indices { pieces[i].stroke = index } }
            pieces.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                buffers.pieces.contents().advanced(by: first * stride).copyMemory(from: base, byteCount: raw.count)
            }
            buffers.infos.append(InkEngineStrokeInfo(color: InkEngineColor.premultiplied(stroke.color), firstPiece: UInt32(first),
                                                     pieceCount: UInt32(pieces.count), cutStart: 0, cutCount: 0,
                                                     window: stroke.window, kind: stroke.kind.rawValue))
            buffers.ranges.append((first, pieces.count))
            buffers.markers.append(stroke.kind == .highlighter ? stroke.bounds : nil)
            if let mask = stroke.mask { buffers.masks[Int(index)] = mask }
            buffers.pieceCount += pieces.count
        }
    }

    /// Sends the stroke table and the cuts of the strokes at `indices`. New buffers each time: a frame still being
    /// drawn keeps the ones it has.
    private func send(cutsOf strokes: [InkEngineStroke], at indices: [Int], to buffers: Buffers) {
        guard buffers.isWhole else { return }
        for index in buffers.cutStrokes { buffers.infos[index].cutCount = 0 }
        var cuts: [InkEngineCut] = []
        for index in indices {
            buffers.infos[index].cutStart = UInt32(cuts.count)
            buffers.infos[index].cutCount = UInt32(strokes[index].cuts.count)
            cuts += strokes[index].cuts
        }
        buffers.cutStrokes = indices
        guard let strokes = buffer(buffers.infos), let cut = buffer(cuts) else { buffers.isWhole = false; return }
        buffers.strokes = strokes
        buffers.cuts = cut
    }

    private func buffer<T>(_ items: [T]) -> MTLBuffer? {
        guard !items.isEmpty else { return empty }
        return items.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }
    }

    // MARK: Drawing

    /// What a frame shows: page points from `origin` at `scale` pixels a point, into a target `pixels` across.
    struct View: Equatable {
        var origin: CGPoint
        var scale: CGFloat
        var pixels: CGSize
        /// How many pixels an edge fades over, nil for the engine's own (`InkEngineTuning.edgePixels`).
        var edgePixels: Float?

        /// The page points the target shows.
        var rect: CGRect {
            CGRect(x: origin.x, y: origin.y, width: pixels.width / scale, height: pixels.height / scale)
        }
    }

    /// One layer of ink to draw: a page's buffers and which of its strokes to draw (nil for all of them).
    struct Layer {
        var buffers: Buffers
        var strokes: [Int]?
    }

    /// Encodes one frame: the page's paper (`page`, when given: white page, grey outside it) and then each layer's
    /// strokes in order. Returns the number of pieces drawn, or nil when some could not be: the picture is then not whole.
    @discardableResult
    func encode(_ layers: [Layer], view: View, page: CGSize?, into texture: MTLTexture, commandBuffer: MTLCommandBuffer,
                clear: MTLClearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)) -> Int? {
        guard layers.allSatisfy(\.buffers.isWhole) else { return nil }
        var uniforms = Uniforms(origin: SIMD2(Float(view.origin.x), Float(view.origin.y)),
                                viewport: SIMD2(Float(view.pixels.width), Float(view.pixels.height)),
                                scale: Float(view.scale), aa: view.edgePixels ?? InkEngineTuning.edgePixels,
                                pageSize: SIMD2(Float(page?.width ?? 0), Float(page?.height ?? 0)),
                                outside: SIMD4(0.93, 0.93, 0.94, 1))
        guard let gather = gatherTexture(width: texture.width, height: texture.height) else { return nil }
        let everywhere = MTLScissorRect(x: 0, y: 0, width: texture.width, height: texture.height)
        /// Begins a pass onto `target`, with what every draw reads. `fresh` clears it first.
        func begin(_ target: MTLTexture?, fresh: Bool, buffers: Buffers?) -> MTLRenderCommandEncoder? {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = target
            pass.colorAttachments[0].loadAction = fresh ? .clear : .load
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = target === texture ? clear : MTLClearColor()
            if readsTileMemory {
                pass.colorAttachments[1].texture = gather
                pass.colorAttachments[1].loadAction = .clear
                pass.colorAttachments[1].storeAction = .dontCare
                pass.colorAttachments[1].clearColor = MTLClearColor()
            }
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 3)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 3)
            if let buffers { bind(buffers, encoder) }
            return encoder
        }
        func bind(_ buffers: Buffers, _ encoder: MTLRenderCommandEncoder) {
            encoder.setVertexBuffer(buffers.pieces, offset: 0, index: 0)
            encoder.setFragmentBuffer(buffers.pieces, offset: 0, index: 0)
            encoder.setFragmentBuffer(buffers.strokes, offset: 0, index: 1)
            encoder.setFragmentBuffer(buffers.cuts, offset: 0, index: 2)
        }
        guard var encoder = begin(texture, fresh: true, buffers: nil) else { return nil }
        if page != nil {
            encoder.setRenderPipelineState(pagePipeline)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        var drawn = 0
        for layer in layers {
            bind(layer.buffers, encoder)
            for run in runs(of: layer) {
                drawn += run.count
                var cover: MaskCover?
                if let masked = run.masked, let mask = layer.buffers.masks[masked] {
                    switch maskCover(mask, view: view, width: texture.width, height: texture.height) {
                    case .outOfView: continue
                    case .noMemory: encoder.endEncoding(); return nil
                    case .drawn(let drawn): cover = drawn
                    }
                }
                /// The mask, when there is one, and only the pixels it may show.
                func setMask(_ encoder: MTLRenderCommandEncoder) {
                    guard var cover else { return }
                    encoder.setScissorRect(cover.pixels)
                    encoder.setFragmentTexture(cover.texture, index: 1)
                    encoder.setFragmentBytes(&cover.origin, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 4)
                }
                setMask(encoder)
                guard let marker = run.marker, let bounds = layer.buffers.markers[marker] else {
                    encoder.setRenderPipelineState(cover == nil ? inkPipeline : maskedInkPipeline)
                    draw(run, encoder)
                    if cover != nil { encoder.setScissorRect(everywhere) }
                    continue
                }
                if !readsTileMemory {
                    encoder.endEncoding()
                    guard let adding = begin(gather, fresh: true, buffers: layer.buffers) else { return nil }
                    encoder = adding
                }
                encoder.setRenderPipelineState(markerPipeline)
                draw(run, encoder)
                if !readsTileMemory {
                    encoder.endEncoding()
                    guard let onPage = begin(texture, fresh: false, buffers: layer.buffers) else { return nil }
                    encoder = onPage
                    setMask(encoder)
                    encoder.setFragmentTexture(gather, index: 0)
                }
                var quad = MarkerQuad(low: SIMD2(Float(bounds.minX), Float(bounds.minY)),
                                      high: SIMD2(Float(bounds.maxX), Float(bounds.maxY)), stroke: UInt32(marker))
                encoder.setRenderPipelineState(cover == nil ? markerResolvePipeline : maskedMarkerResolvePipeline)
                encoder.setVertexBytes(&quad, length: MemoryLayout<MarkerQuad>.stride, index: 5)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                if cover != nil { encoder.setScissorRect(everywhere) }
            }
        }
        encoder.endEncoding()
        return drawn
    }

    private func draw(_ run: Run, _ encoder: MTLRenderCommandEncoder) {
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: run.count,
                               baseInstance: run.first)
    }

    /// Pieces next to each other in the piece buffer, drawn together: pen strokes one after another, or one highlighter
    /// stroke (`marker`), whose ink is added up on its own and then laid over the page once, so it is never darker
    /// where it crosses itself.
    private struct Run {
        var first: Int
        var count: Int
        var marker: Int?
        /// The stroke with a mask this run is, which is drawn on its own.
        var masked: Int?
    }

    /// A mask's coverage of the pixels it may show.
    private struct MaskCover {
        var texture: MTLTexture
        var pixels: MTLScissorRect
        var origin: SIMD2<UInt32>
    }

    private enum MaskPicture { case outOfView, noMemory, drawn(MaskCover) }

    /// `mask` as `view` shows it, a texel a pixel, filled by Core Graphics. Made for each picture: finished ink is drawn once.
    private func maskCover(_ mask: InkEngineMask, view: View, width: Int, height: Int) -> MaskPicture {
        let box = mask.path.boundingBoxOfPath
        guard !box.isNull, !box.isInfinite else { return .outOfView }
        let shown = CGRect(x: (box.minX - view.origin.x) * view.scale, y: (box.minY - view.origin.y) * view.scale,
                           width: box.width * view.scale, height: box.height * view.scale)
            .insetBy(dx: -1, dy: -1).integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !shown.isNull, shown.width >= 1, shown.height >= 1 else { return .outOfView }
        let columns = Int(shown.width), rows = Int(shown.height)
        guard let context = CGContext(data: nil, width: columns, height: rows, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let data = context.data else { return .noMemory }
        context.translateBy(x: -shown.minX, y: CGFloat(rows) + shown.minY)
        context.scaleBy(x: view.scale, y: -view.scale)
        context.translateBy(x: -view.origin.x, y: -view.origin.y)
        context.addPath(mask.path)
        context.setFillColor(gray: 1, alpha: 1)
        context.fillPath(using: mask.evenOdd ? .evenOdd : .winding)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: columns, height: rows, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { return .noMemory }
        texture.replace(region: MTLRegionMake2D(0, 0, columns, rows), mipmapLevel: 0, withBytes: data, bytesPerRow: context.bytesPerRow)
        let x = Int(shown.minX), y = Int(shown.minY)
        return .drawn(MaskCover(texture: texture, pixels: MTLScissorRect(x: x, y: y, width: columns, height: rows),
                                origin: SIMD2(UInt32(x), UInt32(y))))
    }

    /// The runs that draw the layer's strokes, in order.
    private func runs(of layer: Layer) -> [Run] {
        let ranges = layer.buffers.ranges, markers = layer.buffers.markers
        var runs: [Run] = []
        var open: Run?
        for stroke in layer.strokes ?? Array(ranges.indices) {
            let (first, count) = ranges[stroke]
            guard count > 0 else { continue }
            let isMarker = markers[stroke] != nil, isMasked = layer.buffers.masks[stroke] != nil
            if !isMarker, !isMasked, let run = open, run.first + run.count == first {
                open!.count += count
                continue
            }
            if let run = open { runs.append(run) }
            open = nil
            if isMarker || isMasked {
                runs.append(Run(first: first, count: count, marker: isMarker ? stroke : nil, masked: isMasked ? stroke : nil))
            }
            else { open = Run(first: first, count: count) }
        }
        if let run = open { runs.append(run) }
        return runs
    }

    private func gatherTexture(width: Int, height: Int) -> MTLTexture? {
        if let gather, gather.width == width, gather.height == height { return gather }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.gatherFormat, width: width,
                                                                  height: height, mipmapped: false)
        descriptor.usage = readsTileMemory ? .renderTarget : [.renderTarget, .shaderRead]
        descriptor.storageMode = readsTileMemory ? .memoryless : .private
        gather = device.makeTexture(descriptor: descriptor)
        return gather
    }

    // MARK: Offscreen

    /// A texture `pixels` across that the CPU can read.
    func readableTexture(_ pixels: CGSize) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: max(1, Int(pixels.width)),
                                                                  height: max(1, Int(pixels.height)), mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        return device.makeTexture(descriptor: descriptor)
    }

    /// Draws `strokes` offscreen over transparent, waits, and returns RGBA8 pixels (premultiplied, rows top down) and
    /// the GPU time in milliseconds. Nil when the GPU did not draw all of it: it had no memory, or iPadOS refused the work
    /// because the app is in the background.
    func image(_ strokes: [InkEngineStroke], view: View) -> (pixels: [UInt8], gpuMs: Double)? {
        image(Layer(buffers: buffers(for: strokes), strokes: nil), view: view)
    }

    func image(_ layer: Layer, view: View) -> (pixels: [UInt8], gpuMs: Double)? {
        guard let texture = readableTexture(view.pixels), let commandBuffer = queue.makeCommandBuffer() else { return nil }
        guard encode([layer], view: view, page: nil, into: texture, commandBuffer: commandBuffer) != nil else { return nil }
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        guard commandBuffer.status == .completed, commandBuffer.error == nil else { return nil }
        let width = texture.width, height = texture.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        texture.getBytes(&pixels, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        if pixelFormat == .bgra8Unorm {
            for i in stride(from: 0, to: pixels.count, by: 4) { pixels.swapAt(i, i + 2) }
        }
        return (pixels, (commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) * 1000)
    }

    // MARK: The shader

    struct Uniforms {
        var origin: SIMD2<Float>
        var viewport: SIMD2<Float>
        var scale: Float
        var aa: Float
        var pageSize: SIMD2<Float>
        var outside: SIMD4<Float>
    }

    /// The page rectangle one highlighter stroke covers, and which stroke it is. The layout is the shader's.
    private struct MarkerQuad {
        var low: SIMD2<Float>
        var high: SIMD2<Float>
        var stroke: UInt32
        var pad: UInt32 = 0
    }
}
