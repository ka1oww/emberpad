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
    private var scratch: [MTLBuffer] = []
    private var scratchIndex = 0

    enum Failure: Error { case noDevice, noQueue, noFunction(String) }

    init(device: MTLDevice? = MTLCreateSystemDefaultDevice(), pixelFormat: MTLPixelFormat = .bgra8Unorm) throws {
        guard let device else { throw Failure.noDevice }
        guard let queue = device.makeCommandQueue() else { throw Failure.noQueue }
        self.device = device
        self.queue = queue
        self.pixelFormat = pixelFormat
        let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
        func pipeline(_ vertex: String, _ fragment: String) throws -> MTLRenderPipelineState {
            guard let v = library.makeFunction(name: vertex) else { throw Failure.noFunction(vertex) }
            guard let f = library.makeFunction(name: fragment) else { throw Failure.noFunction(fragment) }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = v
            descriptor.fragmentFunction = f
            let color = descriptor.colorAttachments[0]!
            color.pixelFormat = pixelFormat
            // Premultiplied "over".
            color.isBlendingEnabled = true
            color.sourceRGBBlendFactor = .one
            color.sourceAlphaBlendFactor = .one
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }
        inkPipeline = try pipeline("inkVertex", "inkFragment")
        pagePipeline = try pipeline("pageVertex", "pageFragment")
    }

    // MARK: The page on the GPU

    /// A page's strokes as the GPU reads them. Made again when the page's revision changes.
    final class Buffers {
        let revision: Int
        let pieces: MTLBuffer
        let strokes: MTLBuffer
        let cuts: MTLBuffer
        /// Each stroke's first piece and count, as in the stroke table.
        let ranges: [(first: UInt32, count: UInt32)]
        let pieceCount: Int
        var bytes: Int { pieces.length + strokes.length + cuts.length }

        fileprivate init(revision: Int, pieces: MTLBuffer, strokes: MTLBuffer, cuts: MTLBuffer,
                         ranges: [(first: UInt32, count: UInt32)], pieceCount: Int) {
            self.revision = revision; self.pieces = pieces; self.strokes = strokes; self.cuts = cuts
            self.ranges = ranges; self.pieceCount = pieceCount
        }
    }

    func buffers(for strokes: [InkEngineStroke], revision: Int) -> Buffers {
        var pieces: [InkEnginePiece] = []
        pieces.reserveCapacity(strokes.reduce(0) { $0 + $1.pieces.count })
        var infos: [InkEngineStrokeInfo] = []
        infos.reserveCapacity(strokes.count)
        var cuts: [InkEngineCut] = []
        var ranges: [(first: UInt32, count: UInt32)] = []
        ranges.reserveCapacity(strokes.count)
        for (index, stroke) in strokes.enumerated() {
            let first = UInt32(pieces.count)
            for var piece in stroke.pieces {
                piece.stroke = UInt32(index)
                pieces.append(piece)
            }
            infos.append(InkEngineStrokeInfo(color: InkEngineColor.premultiplied(stroke.color), firstPiece: first,
                                             pieceCount: UInt32(stroke.pieces.count), cutStart: UInt32(cuts.count),
                                             cutCount: UInt32(stroke.cuts.count), window: stroke.window,
                                             kind: stroke.kind.rawValue))
            cuts += stroke.cuts
            ranges.append((first, UInt32(stroke.pieces.count)))
        }
        return Buffers(revision: revision, pieces: buffer(pieces), strokes: buffer(infos), cuts: buffer(cuts),
                       ranges: ranges, pieceCount: pieces.count)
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
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = clear
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return 0 }
        var uniforms = Uniforms(origin: SIMD2(Float(view.origin.x), Float(view.origin.y)),
                                viewport: SIMD2(Float(view.pixels.width), Float(view.pixels.height)),
                                scale: Float(view.scale), aa: 1,
                                pageSize: SIMD2(Float(page?.width ?? 0), Float(page?.height ?? 0)),
                                outside: SIMD4(0.93, 0.93, 0.94, 1))
        if page != nil {
            encoder.setRenderPipelineState(pagePipeline)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 3)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        encoder.setRenderPipelineState(inkPipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 3)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 3)
        var drawn = 0
        for layer in layers {
            let indices = pieceIndices(layer)
            guard !indices.isEmpty else { continue }
            let list = scratchBuffer(for: indices)
            encoder.setVertexBuffer(layer.buffers.pieces, offset: 0, index: 0)
            encoder.setVertexBuffer(list, offset: 0, index: 4)
            encoder.setFragmentBuffer(layer.buffers.pieces, offset: 0, index: 0)
            encoder.setFragmentBuffer(layer.buffers.strokes, offset: 0, index: 1)
            encoder.setFragmentBuffer(layer.buffers.cuts, offset: 0, index: 2)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: indices.count)
            drawn += indices.count
        }
        encoder.endEncoding()
        return drawn
    }

    private func pieceIndices(_ layer: Layer) -> [UInt32] {
        let ranges = layer.buffers.ranges
        var indices: [UInt32] = []
        if let strokes = layer.strokes {
            indices.reserveCapacity(strokes.reduce(0) { $0 + Int(ranges[$1].count) })
            for stroke in strokes {
                let (first, count) = ranges[stroke]
                for i in 0..<count { indices.append(first + i) }
            }
        } else {
            indices = (0..<UInt32(layer.buffers.pieceCount)).map { $0 }
        }
        return indices
    }

    /// A buffer for the frame's list of pieces, from a ring of three so the GPU never reads one being written.
    private func scratchBuffer(for indices: [UInt32]) -> MTLBuffer {
        let length = indices.count * MemoryLayout<UInt32>.stride
        if scratch.count < 6 { scratch.append(device.makeBuffer(length: max(length, 4096), options: .storageModeShared)!) }
        scratchIndex = (scratchIndex + 1) % scratch.count
        if scratch[scratchIndex].length < length {
            scratch[scratchIndex] = device.makeBuffer(length: length * 2, options: .storageModeShared)!
        }
        let target = scratch[scratchIndex]
        indices.withUnsafeBytes { target.contents().copyMemory(from: $0.baseAddress!, byteCount: length) }
        return target
    }

    /// The bytes the renderer holds in its own scratch buffers.
    var scratchBytes: Int { scratch.reduce(0) { $0 + $1.length } }

    // MARK: Offscreen

    /// A texture `pixels` across that the CPU can read.
    func readableTexture(_ pixels: CGSize) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: max(1, Int(pixels.width)),
                                                                  height: max(1, Int(pixels.height)), mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        return device.makeTexture(descriptor: descriptor)
    }

    /// Draws `strokes` offscreen over transparent, waits, and returns straight-alpha-free RGBA8 pixels (premultiplied,
    /// rows top down) and the GPU time in milliseconds.
    func image(_ strokes: [InkEngineStroke], view: View) -> (pixels: [UInt8], gpuMs: Double)? {
        guard let texture = readableTexture(view.pixels), let commandBuffer = queue.makeCommandBuffer() else { return nil }
        let layer = Layer(buffers: buffers(for: strokes, revision: 0), strokes: nil)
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
                          constant U& u [[buffer(3)]], const device uint* list [[buffer(4)]]) {
        uint index = list[iid];
        Piece s = pieces[index];
        float2 d = s.b - s.a; float len = length(d);
        d = len > 1e-5 ? d / len : float2(1, 0);
        float2 n = float2(-d.y, d.x);
        float R = max(s.ra, s.rb) + 1.5 * u.aa / u.scale;
        float2 p = (vid < 2 ? s.a - d * R : s.b + d * R) + n * ((vid & 1) ? R : -R);
        VOut o; o.pos = toClip(p, u); o.p = p; o.piece = index; return o;
    }

    static float cross2(float2 a, float2 b) { return a.x * b.y - a.y * b.x; }

    // Inigo Quilez's uneven capsule (MIT): the distance to a segment with radius ra at pa and rb at pb.
    static float sdUnevenCapsule(float2 p, float2 pa, float2 pb, float ra, float rb) {
        p -= pa; pb -= pa; float h = dot(pb, pb);
        float b = ra - rb;
        if (h <= b * b + 1e-6) return min(length(p) - ra, length(p - pb) - rb);
        float2 q = float2(dot(p, float2(pb.y, -pb.x)), dot(p, pb)) / h;
        q.x = abs(q.x);
        float2 c = float2(sqrt(h - b * b), b);
        float k = cross2(c, q), m = dot(c, q), nn = dot(q, q);
        if (k < 0.0) return sqrt(h * nn) - ra;
        else if (k > c.x) return sqrt(h * (nn + 1.0 - 2.0 * q.y)) - rb;
        return m - ra;
    }

    // In the nib's own space its ellipse is a circle: the long axis kept, the short one stretched to match.
    static float2 toNib(float2 p, float2 axis, float aspect) {
        return float2(dot(p, axis), dot(p, float2(-axis.y, axis.x)) / aspect);
    }

    static float pieceDistance(float2 p, Piece s) {
        if (s.aspect >= 0.999) return sdUnevenCapsule(p, s.a, s.b, s.ra, s.rb);
        return sdUnevenCapsule(toNib(p, s.axis, s.aspect), toNib(s.a, s.axis, s.aspect), toNib(s.b, s.axis, s.aspect), s.ra, s.rb);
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
        // Distance per pixel, from the screen-space change of the nib-space distance: a nib-space distance is not a
        // page distance across the nib, so the edge's softness is measured where it is drawn.
        float g = max(length(float2(dfdx(d), dfdy(d))), 1e-6);
        if (st.kind == 3u) {
            // The eraser's outline: a ring a pixel and a half wide.
            float ring = abs(d) - 0.75 / u.scale;
            return st.color * saturate(0.5 - ring * u.scale);
        }
        float cov = saturate(0.5 - d / g);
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
        float4 color = st.color;
        if (st.kind == 2u) {
            // The marker lays about as much ink down whichever way its nib lies: wider is paler.
            float2 dir = s.b - s.a; float len = length(dir);
            float across = len > 1e-5 ? abs(cross2(dir / len, s.axis)) : 1.0;
            color *= mix(\(InkEngineNib.markerOpacityAlong), \(InkEngineNib.markerOpacityAcross), across);
        }
        return color * cov;
    }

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
