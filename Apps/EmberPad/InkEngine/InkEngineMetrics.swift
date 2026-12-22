#if DEBUG
import Darwin
import Foundation

/// EP223 stage 0: the numbers the spike is judged on (EP222 report, section 15), and how they are worked out. The
/// Device checks screen shows them and the device stress test records them, from the same code.
enum InkEnginePassMarks {
    /// Pen to ink, 95th percentile, in milliseconds.
    static let penToInkP95Ms: Double = 28
    /// Redrawing the visible screen, on the iPad Air 4's A14, in milliseconds.
    static let redrawMs: Double = 8
    /// Frames a second while a pinch zooms the page.
    static let pinchFPS: Double = 55
    /// Memory above a PDF-only baseline, in megabytes.
    static let memoryAboveBaselineMB: Double = 150
    /// The look: the share of inked pixels that differ from PencilKit's (EP222 report 4.9's example threshold).
    static let lookShare: Double = 0.03
}

/// A set of timings in milliseconds, summarised as the stress test reports them.
struct InkEngineSeries: Codable, Equatable {
    var values: [Double] = []

    mutating func add(_ value: Double) { if value.isFinite { values.append(value) } }

    var count: Int { values.count }
    var p50: Double? { Self.percentile(values, 0.50) }
    var p95: Double? { Self.percentile(values, 0.95) }
    var max: Double? { values.max() }
    var mean: Double? { values.isEmpty ? nil : values.reduce(0, +) / Double(values.count) }

    /// The nearest-rank percentile: the smallest value with at least `p` of the values at or below it.
    static func percentile(_ values: [Double], _ p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let rank = Int((p * Double(sorted.count)).rounded(.up))
        return sorted[Swift.max(0, Swift.min(sorted.count - 1, rank - 1))]
    }

    /// "p50 / p95 / max" in whole or tenth milliseconds, or "-" when empty.
    var summary: String {
        guard let p50, let p95, let max else { return "-" }
        return String(format: "%.1f / %.1f / %.1f ms (n=%d)", p50, p95, max, count)
    }
}

/// Pen-to-ink accounting. Each Pencil sample is noted with its own time when it reaches the engine; each frame the
/// engine draws takes every sample noted since the last frame; when that frame is on the screen its samples' times
/// to the screen are the pen-to-ink times. Times are host seconds (`CACurrentMediaTime`, the clock `UITouch` uses).
struct InkEngineLatencyLedger {
    private(set) var pending: [Double] = []
    private var frames: [Int: [Double]] = [:]
    private(set) var penToInk = InkEngineSeries()
    /// From the sample to the frame's GPU work finishing: the part the engine controls.
    private(set) var penToGPU = InkEngineSeries()
    /// Frames shown without a presentation time (a Simulator, or a frame the system dropped): their samples are timed
    /// to the GPU only.
    private(set) var framesWithoutPresentTime = 0

    mutating func sample(at time: Double) { pending.append(time) }

    /// Hands the pending samples to frame `id`; returns how many it took.
    @discardableResult
    mutating func frameEncoded(_ id: Int) -> Int {
        guard !pending.isEmpty else { return 0 }
        frames[id] = pending
        let count = pending.count
        pending = []
        return count
    }

    mutating func frameCompleted(_ id: Int, gpuDoneAt: Double) {
        for time in frames[id] ?? [] { penToGPU.add((gpuDoneAt - time) * 1000) }
    }

    /// Frame `id` reached the screen at `presentedAt` (0 when the system gave no time).
    mutating func framePresented(_ id: Int, at presentedAt: Double) {
        guard let times = frames.removeValue(forKey: id) else { return }
        guard presentedAt > 0 else {
            framesWithoutPresentTime += 1
            return
        }
        for time in times { penToInk.add((presentedAt - time) * 1000) }
    }

    mutating func reset() { self = InkEngineLatencyLedger() }
}

/// Frames a second over a run of display frames (a pinch): the frames shown over the time they span, and the gaps.
struct InkEngineFrameClock {
    private(set) var times: [Double] = []

    mutating func frame(at time: Double) { times.append(time) }
    mutating func reset() { times = [] }

    var fps: Double? {
        guard times.count > 1, let first = times.first, let last = times.last, last > first else { return nil }
        return Double(times.count - 1) / (last - first)
    }

    var gaps: InkEngineSeries {
        var series = InkEngineSeries()
        for (a, b) in zip(times, times.dropFirst()) { series.add((b - a) * 1000) }
        return series
    }
}

enum InkEngineMemory {
    /// The process's physical footprint, the number iOS ends an app on (as Xcode's memory gauge shows it).
    static func footprintBytes() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
    }

    static func megabytes(_ bytes: UInt64) -> Double { Double(bytes) / 1_048_576 }
}

/// One measured reading against its pass mark, as the screen and the stress summary show it.
struct InkEngineReading: Codable, Equatable {
    var name: String
    var value: Double?
    var unit: String
    var passMark: Double
    /// True when lower is better (a time, memory), false when higher is (frames a second).
    var atMost: Bool

    var passed: Bool? {
        guard let value else { return nil }
        return atMost ? value <= passMark : value >= passMark
    }

    var text: String {
        let shown = value.map { String(format: unit == "%" ? "%.2f" : "%.1f", $0) } ?? "-"
        return "\(shown) \(unit) (pass: \(atMost ? "at most" : "at least") \(String(format: "%g", passMark)) \(unit))"
    }
}
#endif
