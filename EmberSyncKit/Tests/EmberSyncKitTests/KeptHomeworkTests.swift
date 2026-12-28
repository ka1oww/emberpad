import Foundation
import Testing
@testable import EmberSyncKit

/// EP248: which homework instruction the iPad shows, and what it keeps. Made-up worksheets only.
struct KeptHomeworkTests {
    private let paper: PaperKey, otherPaper: PaperKey, bytes: ContentHash, newBytes: ContentHash
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        paper = try PaperKey(rawValue: "Synthetic Subject/Toy Trains")
        otherPaper = try PaperKey(rawValue: "Synthetic Subject/Toy Boats")
        bytes = try ContentHash(rawValue: String(repeating: "1", count: 64))
        newBytes = try ContentHash(rawValue: String(repeating: "2", count: 64))
    }

    /// A lesson of an hour, `hours` after `start`.
    private func lesson(_ letter: String, hours: Double, paper: PaperKey? = nil, bytes: ContentHash? = nil) throws -> HomeworkInstruction {
        let begins = start.addingTimeInterval(hours * 3600)
        return try HomeworkInstruction(id: "2027-01-15-1600-\(letter)", paperKey: paper ?? self.paper, sha256: bytes ?? self.bytes,
                                       lessonStart: begins, lessonEnd: begins.addingTimeInterval(3600), clearInkBefore: begins,
                                       marks: [HomeworkMark(question: "1", page: 0, top: 10, label: HomeworkLabel(left: 10, top: 10, right: 20, bottom: 20))])
    }

    private func shown(_ kept: KeptHomework, hours: Double, paper: PaperKey? = nil, bytes: ContentHash? = nil) -> String? {
        kept.instruction(paperKey: paper ?? self.paper, sha256: bytes ?? self.bytes, now: start.addingTimeInterval(hours * 3600))
            .map { String($0.id.suffix(1)) }
    }

    @Test func theLessonOnNowThenTheNextThenTheLast() throws {
        let kept = try KeptHomework(instructions: [lesson("c", hours: 50), lesson("a", hours: 0), lesson("b", hours: 3)])
        #expect(shown(kept, hours: -10) == "a", "the next to start, however far off")
        #expect(shown(kept, hours: 0.5) == "a")
        #expect(shown(kept, hours: 1) == "b", "a lesson is over at its end, whatever the Mac's list says")
        #expect(shown(kept, hours: 3.5) == "b")
        #expect(shown(kept, hours: 4) == "c")
        #expect(shown(kept, hours: 5_000) == "c", "after the last lesson its marks stay")
        #expect(kept.nextChange(after: start) == start.addingTimeInterval(3600))
        #expect(kept.nextChange(after: start.addingTimeInterval(51 * 3600)) == nil)
    }

    @Test func onlyExactlyThatWorksheet() throws {
        let kept = try KeptHomework(instructions: [lesson("a", hours: 0)])
        #expect(shown(kept, hours: 0, paper: otherPaper) == nil)
        #expect(shown(kept, hours: 0, bytes: newBytes) == nil, "a new version of the PDF gets none of the old marks")
        #expect(shown(kept, hours: 0) == "a")
    }

    @Test func aListWithoutAnEntryTakesNothingAway() throws {
        var kept = KeptHomework()
        try kept.take([lesson("a", hours: 0)], now: start)
        kept.take([], now: start.addingTimeInterval(9_000))
        try kept.take([lesson("b", hours: 5, paper: otherPaper)], now: start.addingTimeInterval(9_000))
        try kept.take([lesson("c", hours: 5, bytes: newBytes)], now: start.addingTimeInterval(9_000))
        #expect(shown(kept, hours: 100) == "a")
        #expect(shown(kept, hours: 100, paper: otherPaper) == "b")
        #expect(shown(kept, hours: 100, bytes: newBytes) == "c")
    }

    @Test func newerOnesForAWorksheetReplaceItsOld() throws {
        var kept = try KeptHomework(instructions: [lesson("a", hours: 0), lesson("b", hours: 30)])
        try kept.take([lesson("c", hours: 60)], now: start.addingTimeInterval(2 * 3600))
        #expect(kept.instructions.map { String($0.id.suffix(1)) } == ["c"], "a file taken back before its lesson goes with the next list")

        // During a lesson its marks stay when only the next lesson's come, and give way to newer ones for the same time.
        kept = try KeptHomework(instructions: [lesson("a", hours: 0)])
        let during = start.addingTimeInterval(1800)
        try kept.take([lesson("b", hours: 3)], now: during)
        #expect(shown(kept, hours: 0.5) == "a")
        #expect(shown(kept, hours: 1) == "b")
        try kept.take([lesson("d", hours: 0)], now: during)
        #expect(shown(kept, hours: 0.5) == "d")
        #expect(kept.instructions.count == 1)
    }

    @Test func theFileComesBackAsItWas() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("KeptHomeworkTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = KeptHomeworkFile(url: root.appendingPathComponent("Homework/kept.json"))
        #expect(file.read() == KeptHomework())
        let kept = try KeptHomework(instructions: [lesson("a", hours: 0.123_456_7), lesson("b", hours: 3)])
        try file.write(kept)
        #expect(KeptHomeworkFile(url: file.url).read() == kept)
        try Data("{".utf8).write(to: file.url)
        #expect(file.read() == KeptHomework(), "a file that cannot be read stops nothing")
    }

    @Test func theFileNeverGrowsWithoutEnd() throws {
        var kept = try KeptHomework(instructions: (0..<KeptHomework.maximumInstructions).map {
            try lesson("a", hours: Double($0), paper: try PaperKey(rawValue: "Synthetic Subject/Paper \($0)"))
        })
        try kept.take([lesson("z", hours: 5_000)], now: start)
        #expect(kept.instructions.count == KeptHomework.maximumInstructions)
        #expect(shown(kept, hours: 0) == "z")
        #expect(try shown(kept, hours: 0, paper: PaperKey(rawValue: "Synthetic Subject/Paper 0")) == nil, "the longest over goes first")
    }
}
