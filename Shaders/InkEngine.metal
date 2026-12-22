// The ink engine's shaders (EP223, EP227). Xcode does not build this file: the app carries the libraries
// scripts/build-ink-shaders.sh makes from it (Apps/EmberPad/InkEngine/*.metallib), so a Mac without Xcode's Metal
// toolchain can still build Ember Slate. After any change here, run that script and commit what it writes;
// scripts/check_ink_shaders.py fails until you do.
//
// READS_TILE is 1 in the iPad's library and 0 in the Simulator's, whose Metal cannot read tile memory.
#include <metal_stdlib>
using namespace metal;

// Whether the stroke has a mask (what PencilKit's partial eraser left of it, or a filled shape's outline): its coverage,
// one texel a pixel, starting at pixel `maskOrigin`.
constant bool MASKED [[function_constant(0)]];

static float maskCover(texture2d<float> mask, constant uint2& maskOrigin, float4 pos) {
    return mask.read(uint2(pos.xy) - maskOrigin).x;
}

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
                            constant U& u [[buffer(3)]],
                            texture2d<float> mask [[texture(1), function_constant(MASKED)]],
                            constant uint2& maskOrigin [[buffer(4), function_constant(MASKED)]]) {
    Piece s = pieces[in.piece];
    StrokeInfo st = strokes[s.stroke];
    // The pixel's own place on the page, not the quad's `in.p`, which two pieces round differently: where they meet, each
    // could then find the other nearer and neither draw the pixel (EP232).
    float2 p = u.origin + in.pos.xy / u.scale;
    float d = pieceDistance(p, s);
    if (st.kind == 3u) {
        // The eraser's outline: a ring a pixel and a half wide.
        float ring = abs(d) - 0.75 / u.scale;
        return st.color * saturate(0.5 - ring * u.scale);
    }
    float cov = saturate(0.5 - d * u.scale / u.aa);
    if (cov <= 0.0) return float4(0);
    float shown = 1.0;
    if (MASKED) { shown = maskCover(mask, maskOrigin, in.pos); if (shown <= 0.0) return float4(0); }
    // The nearest piece of the stroke draws a pixel its neighbours also cover, so the stroke blends once there.
    // Opaque ink a piece covers fully looks the same however often it is drawn, so only its edge is shared.
    bool shared = cov < 0.999 || st.color.w < 0.999;
    uint lo = in.piece - min(in.piece - st.firstPiece, st.window);
    uint hi = min(st.firstPiece + st.pieceCount - 1u, in.piece + st.window);
    for (uint j = lo; shared && j <= hi; j++) {
        if (j == in.piece) continue;
        float dj = pieceDistance(p, pieces[j]);
        if (dj < d || (dj == d && j < in.piece)) return float4(0);
    }
    // The partial eraser's cuts: exactly its circle, swept.
    for (uint c = 0; c < st.cutCount; c++) {
        Cut cut = cuts[st.cutStart + c];
        cov *= saturate(0.5 + capsule(p, cut.a, cut.b, cut.radius) * u.scale);
    }
    return st.color * (cov * shown);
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
                                        const device Cut* cuts [[buffer(2)]], constant U& u [[buffer(3)]],
                                        texture2d<float> mask [[texture(1), function_constant(MASKED)]],
                                        constant uint2& maskOrigin [[buffer(4), function_constant(MASKED)]]) {
    StrokeInfo st = strokes[in.stroke];
    float4 ours = st.color * markerCover(ink, in.p, st, cuts, u);
    if (MASKED) ours *= maskCover(mask, maskOrigin, in.pos);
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
                                        const device Cut* cuts [[buffer(2)]], constant U& u [[buffer(3)]],
                                        texture2d<float> mask [[texture(1), function_constant(MASKED)]],
                                        constant uint2& maskOrigin [[buffer(4), function_constant(MASKED)]]) {
    StrokeInfo st = strokes[in.stroke];
    float4 ours = st.color * markerCover(gathered.read(uint2(in.pos.xy)).x, in.p, st, cuts, u);
    if (MASKED) ours *= maskCover(mask, maskOrigin, in.pos);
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
