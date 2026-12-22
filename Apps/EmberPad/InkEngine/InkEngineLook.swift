#if DEBUG
import CoreGraphics
import Foundation
import PencilKit
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// EP223 stage 0: how close the engine's ink looks to PencilKit's. Both draw the same strokes at the same scale over
/// white paper, and the pixels are compared. A pixel is inked when either picture is at least `inked` of the ink's
/// full strength darker than the paper in some channel; it differs when the two pictures differ there by more than
/// `threshold` (a quarter) of the ink's full strength in some channel (EP222 report 4.9: "differing by more than a
/// quarter of their opacity"). The ink's full strength is the darkest PencilKit draws it: about 0.95 for black pen
/// ink, about 0.25 for a yellow highlight, so a pale highlight is judged as strictly as the pen. The look's number is
/// the share of inked pixels that differ.
struct InkEngineLookResult: Equatable, CustomStringConvertible {
    var inkedPixels: Int
    var differingPixels: Int
    /// The mean difference over inked pixels, as a share of the ink's full strength.
    var meanDifference: Double
    /// Pixels the engine inks that PencilKit leaves bare, and the other way round (each at `threshold`).
    var engineOnly: Int
    var pencilKitOnly: Int

    var share: Double { inkedPixels == 0 ? 0 : Double(differingPixels) / Double(inkedPixels) }

    var description: String {
        String(format: "%.2f%% of %d inked pixels differ (mean difference %.3f; engine-only %d, PencilKit-only %d)",
               share * 100, inkedPixels, meanDifference, engineOnly, pencilKitOnly)
    }
}

enum InkEngineLook {
    /// A pixel counts as inked when either picture is this share of the ink's full strength darker than the paper.
    static let inked: Double = 0.1
    /// Two pictures differ at a pixel by more than this share of the ink's full strength, in some channel.
    static let threshold: Double = 0.25
    /// The scale the look is judged at, pixels a point (EP222 report 4.9).
    static let scale: CGFloat = 2

    /// Bare paper, clear or white, `blankRun` bytes from `i`: most of a page, and worth passing over at once.
    static let blankRun = 64
    private static let clear = [UInt8](repeating: 0, count: blankRun), white = [UInt8](repeating: 255, count: blankRun)
    static func isBlank(_ pixels: [UInt8], at i: Int) -> Bool {
        guard i + blankRun <= pixels.count else { return false }
        return pixels.withUnsafeBytes { memcmp($0.baseAddress! + i, clear, blankRun) == 0 || memcmp($0.baseAddress! + i, white, blankRun) == 0 }
    }

    /// The ink's full strength in a picture: its darkest pixel's darkness over white in any channel.
    static func strength(_ pixels: [UInt8]) -> Double {
        var darkest = 0.0
        var i = 0
        while i < pixels.count {
            if i % blankRun == 0, isBlank(pixels, at: i) { i += blankRun; continue }
            let a = Double(pixels[i + 3]) / 255
            for c in 0..<3 { darkest = max(darkest, a - Double(pixels[i + c]) / 255) }
            i += 4
        }
        return darkest
    }

    /// Compares two RGBA8 premultiplied pictures of the same size, each laid over white paper, at the ink's full
    /// `strength` (by default PencilKit's darkest pixel).
    static func compare(_ engine: [UInt8], _ pencilKit: [UInt8], strength: Double? = nil) -> InkEngineLookResult {
        precondition(engine.count == pencilKit.count, "pictures of different sizes")
        let full = max(strength ?? Self.strength(pencilKit), 0.02)
        let inkedAt = inked * full, differsAt = threshold * full
        var inkedCount = 0, differing = 0, engineOnly = 0, pencilKitOnly = 0
        var total = 0.0
        var i = 0
        while i < engine.count {
            if i % blankRun == 0, isBlank(engine, at: i), isBlank(pencilKit, at: i) { i += blankRun; continue }
            let ae = Double(engine[i + 3]) / 255, ap = Double(pencilKit[i + 3]) / 255
            var darkE = 0.0, darkP = 0.0, diff = 0.0
            for c in 0..<3 {
                // Over white: premultiplied colour plus the white the ink lets through.
                let e = Double(engine[i + c]) / 255 + 1 - ae
                let p = Double(pencilKit[i + c]) / 255 + 1 - ap
                darkE = max(darkE, 1 - e); darkP = max(darkP, 1 - p); diff = max(diff, abs(e - p))
            }
            if darkE >= inkedAt || darkP >= inkedAt {
                inkedCount += 1
                total += diff / full
                if diff > differsAt {
                    differing += 1
                    if darkE > darkP { engineOnly += 1 } else { pencilKitOnly += 1 }
                }
            }
            i += 4
        }
        return InkEngineLookResult(inkedPixels: inkedCount, differingPixels: differing,
                                   meanDifference: inkedCount == 0 ? 0 : total / Double(inkedCount),
                                   engineOnly: engineOnly, pencilKitOnly: pencilKitOnly)
    }

    /// PencilKit's own picture of `strokes` over `rect` at `scale`, as RGBA8 premultiplied pixels, rows top down.
    static func pencilKitPixels(_ strokes: [PKStroke], rect: CGRect, scale: CGFloat) -> [UInt8] {
        let drawing = PKDrawing(strokes: strokes)
        let width = Int((rect.width * scale).rounded()), height = Int((rect.height * scale).rounded())
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let image = pencilKitImage(drawing, rect: rect, scale: scale) else { return pixels }
        pixels.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return pixels
    }

    /// PencilKit's picture of `drawing`, in the light appearance (the page is white paper in every theme).
    static func pencilKitImage(_ drawing: PKDrawing, rect: CGRect, scale: CGFloat) -> CGImage? {
        #if canImport(UIKit)
        var image: CGImage?
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            image = drawing.image(from: rect, scale: scale).cgImage
        }
        return image
        #else
        let image = drawing.image(from: rect, scale: scale)
        var proposed = CGRect(origin: .zero, size: CGSize(width: rect.width * scale, height: rect.height * scale))
        return image.cgImage(forProposedRect: &proposed, context: nil, hints: nil)
        #endif
    }

    /// The engine's picture of the same strokes, read from `PKStroke`s as the engine reads a page.
    static func enginePixels(_ strokes: [PKStroke], rect: CGRect, scale: CGFloat, renderer: InkEngineRenderer)
        -> (pixels: [UInt8], gpuMs: Double)? {
        let view = InkEngineRenderer.View(origin: rect.origin, scale: scale,
                                          pixels: CGSize(width: (rect.width * scale).rounded(), height: (rect.height * scale).rounded()))
        return renderer.image(strokes.map { InkEngineStroke($0) }, view: view)
    }

    /// Both pictures of `strokes` and how far apart they are.
    static func measure(_ strokes: [PKStroke], rect: CGRect, scale: CGFloat = scale, renderer: InkEngineRenderer)
        -> (result: InkEngineLookResult, engine: [UInt8], pencilKit: [UInt8])? {
        guard let engine = enginePixels(strokes, rect: rect, scale: scale, renderer: renderer)?.pixels else { return nil }
        let pencilKit = pencilKitPixels(strokes, rect: rect, scale: scale)
        return (compare(engine, pencilKit), engine, pencilKit)
    }

    /// RGBA8 premultiplied pixels as an image.
    static func image(_ pixels: [UInt8], width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, pixels.count == width * height * 4 else { return nil }
        let data = Data(pixels) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Where the two pictures differ by more than `threshold`: red where only the engine inks, blue where only
    /// PencilKit does, faint grey where both ink alike.
    static func differencePixels(_ engine: [UInt8], _ pencilKit: [UInt8], strength: Double? = nil) -> [UInt8] {
        let full = max(strength ?? Self.strength(pencilKit), 0.02)
        var out = [UInt8](repeating: 255, count: engine.count)
        var i = 0
        while i < engine.count {
            let ae = Double(engine[i + 3]) / 255, ap = Double(pencilKit[i + 3]) / 255
            var darkE = 0.0, darkP = 0.0, diff = 0.0
            for c in 0..<3 {
                let e = Double(engine[i + c]) / 255 + 1 - ae, p = Double(pencilKit[i + c]) / 255 + 1 - ap
                darkE = max(darkE, 1 - e); darkP = max(darkP, 1 - p); diff = max(diff, abs(e - p))
            }
            if max(darkE, darkP) >= inked * full, diff > threshold * full {
                out[i] = darkE > darkP ? 230 : 40; out[i + 1] = 40; out[i + 2] = darkE > darkP ? 40 : 230
            } else if max(darkE, darkP) >= inked * full {
                out[i] = 200; out[i + 1] = 200; out[i + 2] = 200
            }
            i += 4
        }
        return out
    }
}
#endif
