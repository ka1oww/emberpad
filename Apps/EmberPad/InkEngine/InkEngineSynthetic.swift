#if DEBUG
import CoreGraphics
import Foundation
import PencilKit
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// EP223 stage 0: synthetic ink, the same on the Mac, in the Simulator and on the iPad. Handwriting-like strokes in
/// EmberPad's own fountain-pen form (`PenFeel`, the shape the pen commits), with a few highlights across rows, on an
/// A3 page. Nothing here comes from a real page.
enum InkEngineSynthetic {
    /// A3 in PDF points, portrait.
    static let a3 = CGSize(width: 842, height: 1191)

    /// A repeatable random sequence.
    struct Random {
        var state: UInt64
        mutating func next() -> CGFloat {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat(state >> 40) / CGFloat(1 << 24)
        }
    }

    #if canImport(UIKit)
    typealias PlatformColor = UIColor
    #else
    typealias PlatformColor = NSColor
    #endif

    static let penColor = PlatformColor(red: 0.05, green: 0.05, blue: 0.08, alpha: 1)
    /// EmberPad's yellow highlight as PencilKit records a Pencil marker stroke: the preset at its drawing alpha.
    static let highlighterColor = PlatformColor(red: 1, green: 1, blue: 0x82 / 255, alpha: 0.68)

    /// A page of handwriting with about `strokes` pen strokes, rows 30 pt apart, plus a highlight over every fifth row.
    static func page(strokes count: Int, size: CGSize = a3, penWidth: CGFloat = 2.5, highlights: Bool = true,
                     seed: UInt64 = 223) -> [PKStroke] {
        var random = Random(state: seed)
        var out: [PKStroke] = []
        var row = 0
        let left: CGFloat = 40, right = size.width - 40
        var y: CGFloat = 60
        let rowHeight: CGFloat = 30
        let date = Date(timeIntervalSince1970: 1_766_000_000)
        while out.count < count {
            var x = left + random.next() * 12
            while x < right - 20, out.count < count {
                // A word of two to five letters, each its own stroke.
                let letters = 2 + Int(random.next() * 4)
                for _ in 0..<letters where out.count < count {
                    let width = 7 + random.next() * 7
                    out.append(penStroke(letter(at: CGPoint(x: x, y: y), width: width, random: &random), width: penWidth,
                                         date: date.addingTimeInterval(Double(out.count))))
                    x += width + 1.5
                }
                x += 10 + random.next() * 8
            }
            if highlights, row % 5 == 2 {
                out.append(highlightStroke(from: CGPoint(x: left, y: y + 2), to: CGPoint(x: min(right, x), y: y + 3),
                                           date: date.addingTimeInterval(Double(out.count))))
            }
            row += 1
            y += rowHeight
            if y > size.height - 50 { y = 60 + CGFloat(row % 3) * 9 }
        }
        return out
    }

    /// The Pencil's path for one cursive-looking letter in a box `width` wide with its baseline at `origin.y`: a
    /// sweep across with a loop or two, sampled about a point apart, as the Pencil reports at writing speed.
    static func letter(at origin: CGPoint, width: CGFloat, random: inout Random) -> [CGPoint] {
        let loops = 1 + CGFloat(Int(random.next() * 2))
        let height = 9 + random.next() * 9
        let phase = random.next() * .pi
        let wobble = 2 + random.next() * 3
        let length = width + height * 2.5
        let steps = max(8, Int(length))
        return (0...steps).map { k in
            let t = CGFloat(k) / CGFloat(steps)
            return CGPoint(x: origin.x + width * t + wobble * sin(2 * .pi * loops * t + phase),
                           y: origin.y - height * 0.5 * (1 - cos(2 * .pi * loops * t)) + 1.5 * sin(5 * t + phase))
        }
    }

    /// A pen stroke through `path` exactly as EmberPad's pen commits it (`PenFeel.stroke`, default settings).
    static func penStroke(_ path: [CGPoint], width: CGFloat, color: PlatformColor = penColor, date: Date) -> PKStroke {
        PenFeel.stroke(pencilPoints(path), color: color, settings: PenFeelSettings(), toolWidth: width, lifted: true,
                       creationDate: date)
    }

    /// A straight highlight from `a` to `b`, in PencilKit's recorded form.
    static func highlightStroke(from a: CGPoint, to b: CGPoint, width: CGFloat = 8, color: PlatformColor = highlighterColor,
                                date: Date) -> PKStroke {
        let steps = max(2, Int(hypot(b.x - a.x, b.y - a.y) / 2))
        return highlightStroke((0...steps).map { k in
            let t = CGFloat(k) / CGFloat(steps)
            return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t + 0.6 * sin(t * 13))
        }, width: width, color: color, date: date)
    }

    /// A highlight along `path` as PencilKit records a Pencil marker stroke: every point has the tool's `markerSize`
    /// and, however the Pencil is held, an azimuth square to the direction of travel, so the nib lies across the
    /// stroke (measured in the Simulator for EP223 with the Pencil held three ways in four directions).
    static func highlightStroke(_ path: [CGPoint], width: CGFloat, color: PlatformColor = highlighterColor, date: Date)
        -> PKStroke {
        let size = markerSize(forWidth: width)
        let points = path.indices.map { k -> PKStrokePoint in
            // The direction over a few points either side, so a hand's tremor does not swing the nib.
            let from = path[max(0, k - 4)], to = path[min(path.count - 1, k + 4)]
            let direction = from == to ? 0 : atan2(to.y - from.y, to.x - from.x)
            return PKStrokePoint(location: path[k], timeOffset: Double(k) / 240, size: size, opacity: 1, force: 1,
                                 azimuth: direction + .pi / 2, altitude: .pi / 4)
        }
        return PKStroke(ink: PKInk(.marker, color: color), path: PKStrokePath(controlPoints: points, creationDate: date))
    }

    /// The point size PencilKit records for a marker tool `width` points wide: 5 by 6.95 for 7.5, 5.39 by 7.49 for 8 and
    /// 14.38 by 19.98 for 19.6 (measured in the Simulator, `InkEngineLookTests`).
    static func markerSize(forWidth width: CGFloat) -> CGSize {
        let across = max(0.7749 * width - 0.812, 0.5)
        return CGSize(width: across, height: 1.39 * across)
    }

    /// Pencil samples along `path`, 1/240 s apart, as `PenFeel` takes them.
    static func pencilPoints(_ path: [CGPoint], force: CGFloat = 1) -> [PKStrokePoint] {
        path.enumerated().map { k, p in
            PKStrokePoint(location: p, timeOffset: Double(k) / 240, size: CGSize(width: 3, height: 3), opacity: 1,
                          force: force, azimuth: 0, altitude: .pi / 3)
        }
    }

    /// Strokes for judging the look: the pen at each of EmberPad's widths, written in every direction and round
    /// tight letters, laid out in a `size` box.
    static func penSampler(widths: [CGFloat] = [1.5, 2.5, 4], seed: UInt64 = 7) -> [PKStroke] {
        var random = Random(state: seed)
        var out: [PKStroke] = []
        let date = Date(timeIntervalSince1970: 1_766_000_000)
        for (row, width) in widths.enumerated() {
            let y = 30 + CGFloat(row) * 70
            // Straight lines in eight directions.
            for k in 0..<8 {
                let angle = CGFloat(k) * .pi / 8
                let centre = CGPoint(x: 30 + CGFloat(k) * 34, y: y)
                let a = CGPoint(x: centre.x - 14 * cos(angle), y: centre.y - 14 * sin(angle))
                let b = CGPoint(x: centre.x + 14 * cos(angle), y: centre.y + 14 * sin(angle))
                let path = (0...30).map { CGPoint(x: a.x + (b.x - a.x) * CGFloat($0) / 30, y: a.y + (b.y - a.y) * CGFloat($0) / 30) }
                out.append(penStroke(path, width: width, date: date))
            }
            // A word of letters.
            var x: CGFloat = 300
            for _ in 0..<6 {
                let w = 8 + random.next() * 6
                out.append(penStroke(letter(at: CGPoint(x: x, y: y + 12), width: w, random: &random), width: width, date: date))
                x += w + 3
            }
            // A dot.
            out.append(penStroke([CGPoint(x: x + 8, y: y + 10), CGPoint(x: x + 8.4, y: y + 10.3)], width: width, date: date))
        }
        return out
    }

    /// Highlights for judging the look: each of EmberPad's highlighter widths drawn across, on a slope, down and round
    /// a curve that crosses itself, laid out in `highlightSamplerRect`.
    static func highlightSampler(widths: [CGFloat] = [7.5, 8, 19.6]) -> [PKStroke] {
        let date = Date(timeIntervalSince1970: 1_766_000_000)
        var out: [PKStroke] = []
        for (column, width) in widths.enumerated() {
            let x = 20 + CGFloat(column) * 200
            out.append(highlightStroke(from: CGPoint(x: x, y: 24), to: CGPoint(x: x + 150, y: 25), width: width, date: date))
            out.append(highlightStroke(from: CGPoint(x: x, y: 60), to: CGPoint(x: x + 110, y: 130), width: width, date: date))
            out.append(highlightStroke(from: CGPoint(x: x + 150, y: 50), to: CGPoint(x: x + 151, y: 130), width: width, date: date))
            out.append(highlightStroke((0...160).map { k in
                let t = CGFloat(k) / 160 * 2 * .pi
                return CGPoint(x: x + 80 + 60 * sin(2 * t), y: 220 + 50 * sin(t))
            }, width: width, date: date))
        }
        return out
    }

    static let highlightSamplerRect = CGRect(x: 0, y: 0, width: 600, height: 300)

    /// The box `penSampler` writes in.
    static let samplerRect = CGRect(x: 0, y: 0, width: 420, height: 220)
}
#endif
