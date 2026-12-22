#if DEBUG
import CoreGraphics
import Foundation
import Metal
import simd

/// EP223 stage 0: the engine's Metal renderer. Each piece of a stroke is drawn as a small quad whose fragment shader
/// works out the exact distance to the piece, so the edge is sharp at any zoom and nothing is tessellated again when
/// the zoom changes. The shader is compiled from source when the renderer is made, so a Release build carries none
/// of it (no `.metal` file is in the app target).
final class InkEngineRenderer {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pixelFormat: MTLPixelFormat
    private let inkPipeline: MTLRenderPipelineState
    private let pagePipeline: MTLRenderPipelineState
    private let markerPipeline: MTLRenderPipelineState
    private let markerResolvePipeline: MTLRenderPipelineState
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

    enum Failure: Error { case noDevice, noQueue, noFunction(String) }

    init(device: MTLDevice? = MTLCreateSystemDefaultDevice(), pixelFormat: MTLPixelFormat = .bgra8Unorm,
         readsTileMemory: Bool = InkEngineRenderer.tileMemoryCanBeRead) throws {
        guard let device else { throw Failure.noDevice }
        guard let queue = device.makeCommandQueue() else { throw Failure.noQueue }
        self.device = device
        self.queue = queue
        self.pixelFormat = pixelFormat
        self.readsTileMemory = readsTileMemory
        let options = MTLCompileOptions()
        options.preprocessorMacros = ["READS_TILE": (readsTileMemory ? 1 : 0) as NSNumber]
        let library = try device.makeLibrary(source: Self.shaderSource, options: options)
        func pipeline(_ vertex: String, _ fragment: String, set: (MTLRenderPipelineColorAttachmentDescriptorArray) -> Void) throws
            -> MTLRenderPipelineState {
            guard let v = library.makeFunction(name: vertex) else { throw Failure.noFunction(vertex) }
            guard let f = library.makeFunction(name: fragment) else { throw Failure.noFunction(fragment) }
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
        markerResolvePipeline = try pipeline("markerResolveVertex", "markerResolveFragment") { attachments in
            if readsTileMemory {
                // The shader reads what is under the highlight and works out the pixel itself.
                attachments[0].isBlendingEnabled = false
                attachments[1].writeMask = .all
            } else {
                attachments[0].sourceRGBBlendFactor = .oneMinusDestinationAlpha
                attachments[0].destinationRGBBlendFactor = .source1Color
            }
        }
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
        fileprivate var infos: [InkEngineStrokeInfo] = []
        fileprivate var cutStrokes: [Int] = []
        var bytes: Int { pieces.length + strokes.length + cuts.length }

        fileprivate init(empty: MTLBuffer) { pieces = empty; strokes = empty; cuts = empty }
    }

    /// `strokes` on the GPU, for a list drawn once (the stroke being written, an offscreen picture).
    func buffers(for strokes: [InkEngineStroke]) -> Buffers {
        let buffers = Buffers(empty: buffer([UInt32]()))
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
            buffers = Buffers(empty: buffer([UInt32]()))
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
            let grown = device.makeBuffer(length: max(room * stride, 64), options: .storageModeShared)!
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
            buffers.pieceCount += pieces.count
        }
    }

    /// Sends the stroke table and the cuts of the strokes at `indices`. New buffers each time: a frame still being
    /// drawn keeps the ones it has.
    private func send(cutsOf strokes: [InkEngineStroke], at indices: [Int], to buffers: Buffers) {
        for index in buffers.cutStrokes { buffers.infos[index].cutCount = 0 }
        var cuts: [InkEngineCut] = []
        for index in indices {
            buffers.infos[index].cutStart = UInt32(cuts.count)
            buffers.infos[index].cutCount = UInt32(strokes[index].cuts.count)
            cuts += strokes[index].cuts
        }
        buffers.cutStrokes = indices
        buffers.strokes = buffer(buffers.infos)
        buffers.cuts = buffer(cuts)
    }

    private func buffer<T>(_ items: [T]) -> MTLBuffer {
        guard !items.isEmpty else { return device.makeBuffer(length: 64, options: .storageModeShared)! }
        return items.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)! }
    }

    // MARK: Drawing

    /// What a frame shows: page points from `origin` at `scale` pixels a point, into a target `pixels` across.
    struct View: Equatable {
        var origin: CGPoint
        var scale: CGFloat
        var pixels: CGSize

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
    /// strokes in order. Returns the number of pieces drawn.
    @discardableResult
    func encode(_ layers: [Layer], view: View, page: CGSize?, into texture: MTLTexture, commandBuffer: MTLCommandBuffer,
                clear: MTLClearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)) -> Int {
        var uniforms = Uniforms(origin: SIMD2(Float(view.origin.x), Float(view.origin.y)),
                                viewport: SIMD2(Float(view.pixels.width), Float(view.pixels.height)),
                                scale: Float(view.scale), aa: InkEngineTuning.edgePixels,
                                pageSize: SIMD2(Float(page?.width ?? 0), Float(page?.height ?? 0)),
                                outside: SIMD4(0.93, 0.93, 0.94, 1))
        let gather = gatherTexture(width: texture.width, height: texture.height)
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
        guard var encoder = begin(texture, fresh: true, buffers: nil) else { return 0 }
        if page != nil {
            encoder.setRenderPipelineState(pagePipeline)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        var drawn = 0
        for layer in layers {
            bind(layer.buffers, encoder)
            for run in runs(of: layer) {
                drawn += run.count
                guard let marker = run.marker, let bounds = layer.buffers.markers[marker] else {
                    encoder.setRenderPipelineState(inkPipeline)
                    draw(run, encoder)
                    continue
                }
                if !readsTileMemory {
                    encoder.endEncoding()
                    guard let adding = begin(gather, fresh: true, buffers: layer.buffers) else { return drawn }
                    encoder = adding
                }
                encoder.setRenderPipelineState(markerPipeline)
                draw(run, encoder)
                if !readsTileMemory {
                    encoder.endEncoding()
                    guard let onPage = begin(texture, fresh: false, buffers: layer.buffers) else { return drawn }
                    encoder = onPage
                    encoder.setFragmentTexture(gather, index: 0)
                }
                var quad = MarkerQuad(low: SIMD2(Float(bounds.minX), Float(bounds.minY)),
                                      high: SIMD2(Float(bounds.maxX), Float(bounds.maxY)), stroke: UInt32(marker))
                encoder.setRenderPipelineState(markerResolvePipeline)
                encoder.setVertexBytes(&quad, length: MemoryLayout<MarkerQuad>.stride, index: 5)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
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
    }

    /// The runs that draw the layer's strokes, in order.
    private func runs(of layer: Layer) -> [Run] {
        let ranges = layer.buffers.ranges, markers = layer.buffers.markers
        var runs: [Run] = []
        var open: Run?
        for stroke in layer.strokes ?? Array(ranges.indices) {
            let (first, count) = ranges[stroke]
            guard count > 0 else { continue }
            let isMarker = markers[stroke] != nil
            if !isMarker, let run = open, run.first + run.count == first {
                open!.count += count
                continue
            }
            if let run = open { runs.append(run) }
            open = nil
            if isMarker { runs.append(Run(first: first, count: count, marker: stroke)) }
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
    /// the GPU time in milliseconds.
    func image(_ strokes: [InkEngineStroke], view: View) -> (pixels: [UInt8], gpuMs: Double)? {
        image(Layer(buffers: buffers(for: strokes), strokes: nil), view: view)
    }

    func image(_ layer: Layer, view: View) -> (pixels: [UInt8], gpuMs: Double)? {
        guard let texture = readableTexture(view.pixels), let commandBuffer = queue.makeCommandBuffer() else { return nil }
        encode([layer], view: view, page: nil, into: texture, commandBuffer: commandBuffer)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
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

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Piece { float2 a; float2 b; float ra; float rb; float2 axis; float aspect; uint stroke; };
    struct StrokeInfo { float4 color; uint firstPiece; uint pieceCount; uint cutStart; uint cutCount; uint window; uint kind; uint2 pad; };
    struct Cut { float2 a; float2 b; float radius; float pad; };
    struct U { float2 origin; float2 viewport; float scale; float aa; float2 pageSize; float4 outside; };
    struct VOut { float4 pos [[position]]; float2 p; uint piece [[flat]]; };

    static float4 toClip(float2 p, constant U& u) {
        float2 px = (p - u.origin) * u.scale;
        float2 ndc = px / u.viewport * 2.0 - 1.0;
        return float4(ndc.x, -ndc.y, 0, 1);
    }

    // Each piece's quad: along the segment, as wide as the nib's long axis either side, with a pixel to spare.
    vertex VOut inkVertex(uint vid [[vertex_id]], uint iid [[instance_id]], const device Piece* pieces [[buffer(0)]],
                          constant U& u [[buffer(3)]]) {
        Piece s = pieces[iid];
        float2 d = s.b - s.a; float len = length(d);
        d = len > 1e-5 ? d / len : float2(1, 0);
        float2 n = float2(-d.y, d.x);
        float R = max(s.ra, s.rb) + 1.5 * u.aa / u.scale;
        float2 p = (vid < 2 ? s.a - d * R : s.b + d * R) + n * ((vid & 1) ? R : -R);
        VOut o; o.pos = toClip(p, u); o.p = p; o.piece = iid; return o;
    }

    static float cross2(float2 a, float2 b) { return a.x * b.y - a.y * b.x; }

    // Inigo Quilez's uneven capsule (MIT): the distance to a segment with radius ra at pa and rb at pb, and its
    // gradient (a unit vector) in y and z.
    static float3 sdUnevenCapsule(float2 p, float2 pa, float2 pb, float ra, float rb) {
        p -= pa; pb -= pa; float h = dot(pb, pb);
        float b = ra - rb;
        float2 e = p - pb;
        float la = length(p), lb = length(e);
        float3 capA = float3(la - ra, p / max(la, 1e-6)), capB = float3(lb - rb, e / max(lb, 1e-6));
        if (h <= b * b + 1e-6) return capA.x < capB.x ? capA : capB;
        float2 n = float2(pb.y, -pb.x);
        float2 q = float2(dot(p, n), dot(p, pb)) / h;
        float side = q.x < 0.0 ? -1.0 : 1.0;
        q.x = abs(q.x);
        float2 c = float2(sqrt(h - b * b), b);
        float k = cross2(c, q);
        if (k < 0.0) return capA;
        if (k > c.x) return capB;
        return float3(dot(c, q) - ra, (c.x * side * n + c.y * pb) / h);
    }

    // In the nib's own space its ellipse is a circle: the long axis kept, the short one stretched to match.
    static float2 toNib(float2 p, float2 axis, float aspect) {
        return float2(dot(p, axis), dot(p, float2(-axis.y, axis.x)) / aspect);
    }

    // The distance to a piece in page points. Across an elliptical nib the nib-space distance grows faster than the
    // page's, so it is divided by how fast it grows (exact at the edge, which is where it matters).
    static float pieceDistance(float2 p, Piece s) {
        if (s.aspect >= 0.999) return sdUnevenCapsule(p, s.a, s.b, s.ra, s.rb).x;
        float3 d = sdUnevenCapsule(toNib(p, s.axis, s.aspect), toNib(s.a, s.axis, s.aspect), toNib(s.b, s.axis, s.aspect), s.ra, s.rb);
        return d.x / length(float2(d.y, d.z / s.aspect));
    }

    static float capsule(float2 p, float2 a, float2 b, float r) {
        float2 pa = p - a, ba = b - a;
        float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-8), 0.0, 1.0);
        return length(pa - ba * h) - r;
    }

    fragment float4 inkFragment(VOut in [[stage_in]], const device Piece* pieces [[buffer(0)]],
                                const device StrokeInfo* strokes [[buffer(1)]], const device Cut* cuts [[buffer(2)]],
                                constant U& u [[buffer(3)]]) {
        Piece s = pieces[in.piece];
        StrokeInfo st = strokes[s.stroke];
        float d = pieceDistance(in.p, s);
        if (st.kind == 3u) {
            // The eraser's outline: a ring a pixel and a half wide.
            float ring = abs(d) - 0.75 / u.scale;
            return st.color * saturate(0.5 - ring * u.scale);
        }
        float cov = saturate(0.5 - d * u.scale / u.aa);
        if (cov <= 0.0) return float4(0);
        // The nearest piece of the stroke draws a pixel its neighbours also cover, so the stroke blends once there.
        // Opaque ink a piece covers fully looks the same however often it is drawn, so only its edge is shared.
        bool shared = cov < 0.999 || st.color.w < 0.999;
        uint lo = in.piece - min(in.piece - st.firstPiece, st.window);
        uint hi = min(st.firstPiece + st.pieceCount - 1u, in.piece + st.window);
        for (uint j = lo; shared && j <= hi; j++) {
            if (j == in.piece) continue;
            float dj = pieceDistance(in.p, pieces[j]);
            if (dj < d || (dj == d && j < in.piece)) return float4(0);
        }
        // The partial eraser's cuts: exactly its circle, swept.
        for (uint c = 0; c < st.cutCount; c++) {
            Cut cut = cuts[st.cutStart + c];
            cov *= saturate(0.5 + capsule(in.p, cut.a, cut.b, cut.radius) * u.scale);
        }
        return st.color * cov;
    }

    // The highlighter. PencilKit's marker is a chisel nib (a stadium) stamped along the path: the ink at a point grows
    // with the length of path travelled while the nib covers it, and levels off at the ink's own alpha. So each piece
    // adds the length of itself that lies under a nib centred on the pixel, and the stroke's sum is laid on once.
    // For a marker piece `ra` and `rb` are the nib's half length and half thickness and `aspect` its flow.
    #if READS_TILE
    struct Gather { float ink [[color(1)]]; };
    #else
    struct Gather { float ink [[color(0)]]; };
    #endif

    fragment Gather markerFragment(VOut in [[stage_in]], const device Piece* pieces [[buffer(0)]], constant U& u [[buffer(3)]]) {
        Piece s = pieces[in.piece];
        float2 perp = float2(-s.axis.y, s.axis.x);
        float2 d = s.b - s.a; float len = max(length(d), 1e-4);
        d /= len;
        float2 v = float2(dot(d, s.axis), dot(d, perp));
        // From the middle of the piece, in the nib's space.
        float2 q = in.p - (s.a + s.b) * 0.5; q = float2(dot(q, s.axis), dot(q, perp));
        float r = s.rb, flat = max(s.ra - s.rb, 0.0), least = 1.0 / (u.scale * len);
        // The nib's flat part: a box. A path along its edge is given a pixel's slope, so the edge fades over a pixel.
        float2 w = float2(abs(v.x) < least ? (v.x < 0.0 ? -least : least) : v.x, abs(v.y) < least ? (v.y < 0.0 ? -least : least) : v.y);
        float2 t0 = (q - float2(flat, r)) / w, t1 = (q + float2(flat, r)) / w;
        float from = max(min(t0.x, t1.x), min(t0.y, t1.y)), to = min(max(t0.x, t1.x), max(t0.y, t1.y));
        if (to <= from) { from = 1e6; to = -1e6; }
        // Its two round ends.
        for (int k = -1; k <= 1; k += 2) {
            float2 e = q - float2(float(k) * flat, 0.0);
            float across = cross2(v, e), reach = r * r - across * across;
            if (reach <= 0.0) continue;
            float mid = dot(e, v), halfChord = sqrt(reach);
            from = min(from, mid - halfChord); to = max(to, mid + halfChord);
        }
        Gather g; g.ink = max(min(to, len * 0.5) - max(from, -len * 0.5), 0.0) * s.aspect;
        return g;
    }

    struct MarkerQuad { float2 low; float2 high; uint stroke; uint pad; };
    struct MOut { float4 pos [[position]]; float2 p; uint stroke [[flat]]; };

    vertex MOut markerResolveVertex(uint vid [[vertex_id]], constant U& u [[buffer(3)]], constant MarkerQuad& quad [[buffer(5)]]) {
        float pad = 2.0 / u.scale;
        float2 p = float2((vid & 1) ? quad.high.x + pad : quad.low.x - pad, vid < 2 ? quad.low.y - pad : quad.high.y + pad);
        MOut o; o.pos = toClip(p, u); o.p = p; o.stroke = quad.stroke; return o;
    }

    // How much of the stroke's strength it has at a pixel: its summed ink levelled off, less the eraser's cuts.
    static float markerCover(float ink, float2 p, StrokeInfo st, const device Cut* cuts, constant U& u) {
        float cov = 1.0 - exp(-ink);
        for (uint c = 0; cov > 0.0 && c < st.cutCount; c++) {
            Cut cut = cuts[st.cutStart + c];
            cov *= saturate(0.5 + capsule(p, cut.a, cut.b, cut.radius) * u.scale);
        }
        return cov;
    }

    // PencilKit's marker never greys the ink it crosses: each channel of that ink is scaled by `c + 0.7 c (1 - c)` of the
    // marker's (measured for EP223, the same at every strength), so black stays black under a yellow highlight.
    static float3 markerTint(float4 color) { float3 c = color.xyz / max(color.w, 1e-4); return c * (1.7 - 0.7 * c); }

    #if READS_TILE
    struct Resolved { float4 color [[color(0)]]; float ink [[color(1)]]; };

    fragment Resolved markerResolveFragment(MOut in [[stage_in]], float4 under [[color(0)]], float ink [[color(1)]],
                                            const device StrokeInfo* strokes [[buffer(1)]],
                                            const device Cut* cuts [[buffer(2)]], constant U& u [[buffer(3)]]) {
        StrokeInfo st = strokes[in.stroke];
        float4 ours = st.color * markerCover(ink, in.p, st, cuts, u);
        Resolved o;
        o.color = float4(ours.xyz * (1.0 - under.w) + under.xyz * (1.0 - ours.w + ours.w * markerTint(st.color)),
                         ours.w + under.w * (1.0 - ours.w));
        // The next highlighter stroke starts from nothing.
        o.ink = 0.0;
        return o;
    }
    #else
    // The same sum, left to the blender: `color` times what the page lets through, and the page times `keep`.
    struct Resolved { float4 color [[color(0), index(0)]]; float4 keep [[color(0), index(1)]]; };

    fragment Resolved markerResolveFragment(MOut in [[stage_in]], texture2d<float> gathered [[texture(0)]],
                                            const device StrokeInfo* strokes [[buffer(1)]],
                                            const device Cut* cuts [[buffer(2)]], constant U& u [[buffer(3)]]) {
        StrokeInfo st = strokes[in.stroke];
        float4 ours = st.color * markerCover(gathered.read(uint2(in.pos.xy)).x, in.p, st, cuts, u);
        Resolved o;
        o.color = ours;
        o.keep = float4(1.0 - ours.w + ours.w * markerTint(st.color), 1.0);
        return o;
    }
    #endif

    vertex float4 pageVertex(uint vid [[vertex_id]]) {
        return float4((vid & 1) ? 1.0 : -1.0, vid < 2 ? -1.0 : 1.0, 0, 1);
    }

    // The paper: transparent on the page (the layer multiplies into white), grey outside it.
    fragment float4 pageFragment(float4 pos [[position]], constant U& u [[buffer(3)]]) {
        float2 p = u.origin + pos.xy / u.scale;
        bool inside = p.x >= 0.0 && p.y >= 0.0 && p.x <= u.pageSize.x && p.y <= u.pageSize.y;
        return inside ? float4(0) : u.outside;
    }
    """
}
#endif
