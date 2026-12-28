import Foundation

/// EP248: the homework instructions the iPad has met, kept for as long as they may still be shown.
///
/// The Mac's list (`Manifest.homework`) drops an instruction once its lesson has ended, or when its file goes, and
/// neither is an order to take marks away. So an instruction leaves only when the Mac lists newer ones for the very same
/// worksheet: the same paper and the same bytes. One for other bytes is never shown on these.
public struct KeptHomework: Equatable, Codable, Sendable {
    public private(set) var instructions: [HomeworkInstruction]

    /// Far more than a year of lessons. Past it, those whose lessons ended longest ago go.
    static let maximumInstructions = 1_000

    public init(instructions: [HomeworkInstruction] = []) { self.instructions = instructions }

    /// Takes the Mac's list. The instructions it has for a worksheet replace the ones kept for it, except one whose
    /// lesson is on now and does not overlap any of theirs: its file only went early.
    public mutating func take(_ list: [HomeworkInstruction], now: Date) {
        let staying = instructions.filter { old in
            let newer = list.filter { $0.isForSameWorksheet(as: old) }
            guard !newer.isEmpty else { return true }
            return old.lessonStart <= now && now < old.lessonEnd
                && newer.allSatisfy { $0.id != old.id && ($0.lessonEnd <= old.lessonStart || old.lessonEnd <= $0.lessonStart) }
        }
        let all = staying + list
        instructions = all.count <= Self.maximumInstructions ? all
            : Array(all.sorted { $0.lessonEnd > $1.lessonEnd }.prefix(Self.maximumInstructions))
    }

    /// The instruction to show on the Student copy with `paperKey` and `sha256` at `now`: the one whose lesson is on,
    /// else the next to start, else the last to have ended. Nil when none was ever for exactly that worksheet.
    public func instruction(paperKey: PaperKey, sha256: ContentHash, now: Date) -> HomeworkInstruction? {
        let own = instructions.filter { $0.paperKey == paperKey && $0.sha256 == sha256 }
        return own.filter { now < $0.lessonEnd }.min { ($0.lessonStart, $0.id) < ($1.lessonStart, $1.id) }
            ?? own.max { ($0.lessonEnd, $0.id) < ($1.lessonEnd, $1.id) }
    }

    /// The next moment `instruction(paperKey:sha256:now:)` can answer differently by itself: a lesson's end.
    public func nextChange(after now: Date) -> Date? { instructions.map(\.lessonEnd).filter { $0 > now }.min() }
}

extension HomeworkInstruction {
    func isForSameWorksheet(as other: HomeworkInstruction) -> Bool { paperKey == other.paperKey && sha256 == other.sha256 }
}

/// Keeps `KeptHomework` in one small file of its own, so an app update or a relaunch keeps the marks. It is no part of the
/// library, the ink or its backup.
public struct KeptHomeworkFile: Sendable {
    public let url: URL
    public init(url: URL) { self.url = url }

    /// Nothing when there is no file yet, or it cannot be read: the marks come again with the Mac's next list.
    public func read() -> KeptHomework {
        guard let data = try? Data(contentsOf: url) else { return KeptHomework() }
        return (try? JSONDecoder().decode(KeptHomework.self, from: data)) ?? KeptHomework()
    }

    /// Written whole beside the old one, then swapped, so a crash leaves one or the other.
    public func write(_ kept: KeptHomework) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(kept).write(to: url, options: .atomic)
    }
}
