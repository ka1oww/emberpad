import CoreGraphics
import Foundation
import Testing
@testable import EmberSyncKit

/// EP194: an upright clip, for social video. Its record is `clip.json` with a schema of its own, so nothing that reads
/// lessons takes it for one; recovery of clips reads only `clip.json`; the Mac's status says it offers clips and what
/// records; and the clip's picture is the focused page whole, wherever the iPad has scrolled or zoomed. Everything
/// here is synthetic, in temporary folders.
@Suite(.serialized)
struct UprightClipTests {
    // MARK: Record and folder

    @Test func aClipIsRecordedAsClipFilesWithASchemaOfItsOwn() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ep194-clip-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(LessonFolder.videoName(segment: 1, kind: .clip) == "clip.mp4")
        #expect(LessonFolder.videoName(segment: 2, kind: .clip) == "clip-2.mp4")
        #expect(LessonFolder.videoName(segment: 1) == "lesson.mp4", "a lesson's files are named as before")
        #expect(LessonKind.lesson.manifestName == "lesson.json" && LessonKind.clip.manifestName == "clip.json")

        let start = Date(timeIntervalSince1970: 1_794_700_000)
        let folder = try LessonFolder.make(in: root, start: start, timeZone: .current)
        var log = Self.log(start: start, kind: .clip)
        log.startFile(LessonFolder.videoName(segment: 1, kind: .clip), at: start)
        log.finish(at: start.addingTimeInterval(30))
        try log.record.write(to: folder)

        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(names == ["clip.json"], "no lesson.json, so the lessons' watcher has nothing to read")
        let record = try LessonRecord.read(from: folder, kind: .clip)
        #expect(record.schema == "emberpad.clip/1" && record.kind == .clip)
        #expect(record.video.width == 1_080 && record.video.height == 1_920)
        #expect(record.files.map(\.name) == ["clip.mp4"])
        #expect(throws: (any Error).self) { try LessonRecord.read(from: folder) }

        // A lesson's record is as before.
        #expect(Self.log(start: start, kind: .lesson).record.schema == "emberpad.lesson/1")
        #expect(Self.log(start: start, kind: .lesson).record.kind == .lesson)
    }

    @Test func clipsAndLessonsAreEachRecoveredOnlyFromTheirOwnRecords() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ep194-recovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_794_700_000)
        let clipFolder = try LessonFolder.make(in: root, start: start, timeZone: .current)
        var clip = Self.log(start: start, kind: .clip)
        clip.startFile("clip.mp4", at: start)
        clip.touch(at: start.addingTimeInterval(20))
        try clip.record.write(to: clipFolder)
        let lessonFolder = try LessonFolder.make(in: root, start: start, timeZone: .current)
        var lesson = Self.log(start: start, kind: .lesson)
        lesson.touch(at: start.addingTimeInterval(40))
        try lesson.record.write(to: lessonFolder)

        #expect(LessonRecovery.recover(in: root, kind: .clip).map(\.lastPathComponent) == [clipFolder.lastPathComponent])
        let recovered = try LessonRecord.read(from: clipFolder, kind: .clip)
        #expect(recovered.status == .interrupted && recovered.endedAt == start.addingTimeInterval(20))
        #expect(recovered.schema == LessonRecord.clipSchema)
        #expect(try LessonRecord.read(from: lessonFolder).status == .recording, "a clip recovery leaves lessons alone")

        #expect(LessonRecovery.recover(in: root).map(\.lastPathComponent) == [lessonFolder.lastPathComponent])
        #expect(LessonRecovery.recover(in: root, kind: .clip).isEmpty)
    }

    // MARK: Status

    @Test func theStatusSaysClipsAreOfferedAndWhatRecordsAndAnOlderOneSaysNeither() throws {
        let recording = PresentLessonStatus(state: .recording, startedAt: Date(timeIntervalSince1970: 1_794_700_000),
                                            micName: "BOYA BY-M1", kind: .clip, offersClips: true)
        #expect(try PresentCodec.decodeReply(PresentCodec.encode(.lesson(recording))) == .lesson(recording))
        #expect(recording.recordsClip)
        #expect(!PresentLessonStatus(state: .recording, kind: .lesson).recordsClip)
        #expect(!PresentLessonStatus(state: .idle, kind: .clip).recordsClip)

        guard case .lesson(let older) = try PresentCodec.decodeReply(PresentCodec.encode(.lesson(PresentLessonStatus(state: .recording))))
        else {
            Issue.record("not a lesson reply")
            return
        }
        #expect(older.kind == nil && older.offersClips == nil && !older.recordsClip, "an older Companion records lessons only")

        var update = PresentUpdate(seq: 3)
        update.lesson = PresentLessonCommand(action: .startClip)
        #expect(try PresentCodec.decodeUpdate(PresentCodec.encode(update)) == update)
    }

    // MARK: Picture

    /// The iPad zoomed into the lower part of page 2 with page 3's top in view: the clip shows page 2 whole, its own
    /// stroke, laser and trail only, with no margin.
    @Test func theClipShowsTheFocusedPageWholeWhereverTheIPadIsScrolledOrZoomed() {
        let second = PresentedView.PlacedPage(pageIndex: 1, frame: CGRect(x: 0, y: 0, width: 612, height: 792), inkRevision: 4)
        let third = PresentedView.PlacedPage(pageIndex: 2, frame: CGRect(x: 0, y: 812, width: 612, height: 792), inkRevision: 0)
        let page = PresentedView.Page(
            documentID: UUID(), framing: "presenterPage", focusedPageIndex: 1,
            visibleRect: CGRect(x: 100, y: 500, width: 400, height: 225), margin: 0.02, pages: [second, third],
            liveStrokes: [.init(pageIndex: 1, points: [CGPoint(x: 1, y: 2)], rgba: [0, 0, 0, 1], width: 2),
                          .init(pageIndex: 2, points: [CGPoint(x: 3, y: 4)], rgba: [0, 0, 0, 1], width: 2)],
            laser: .init(pageIndex: 2, location: CGPoint(x: 5, y: 6)),
            laserTrail: [.init(pageIndex: 1, from: .zero, to: CGPoint(x: 1, y: 1), opacity: 1),
                         .init(pageIndex: 2, from: .zero, to: CGPoint(x: 1, y: 1), opacity: 1)])

        let whole = page.wholeFocusedPage
        #expect(whole.visibleRect == second.frame)
        #expect(whole.margin == 0)
        #expect(whole.pages == [second])
        #expect(whole.liveStrokes.map(\.pageIndex) == [1])
        #expect(whole.laser == nil, "the laser is on the page below")
        #expect(whole.laserTrail.map(\.pageIndex) == [1])
        #expect(whole.documentID == page.documentID && whole.role == page.role)

        // Scrolled on to page 3: the clip turns to it.
        var turned = page
        turned.focusedPageIndex = 2
        #expect(turned.wholeFocusedPage.visibleRect == third.frame)
        #expect(turned.wholeFocusedPage.laser?.pageIndex == 2)

        // A focused page not among those shown falls back to the first shown.
        var elsewhere = page
        elsewhere.focusedPageIndex = 7
        #expect(elsewhere.wholeFocusedPage.pages == [second])
    }

    static func log(start: Date, kind: LessonKind) -> LessonLog {
        let portrait = kind == .clip
        return LessonLog(start: start, origin: .ipad, microphone: .init(name: "BOYA", preferred: true, sampleRate: 48_000, channels: 1),
                         video: .init(codec: "h264", width: portrait ? 1_080 : 1_920, height: portrait ? 1_920 : 1_080, maxFrameRate: 30),
                         audio: .init(codec: "aac", sampleRate: 48_000, channels: 1, bitRate: 192_000), kind: kind)
    }
}
