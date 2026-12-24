import AppKit
import AVFoundation
import EmberSyncKit
import XCTest
@testable import EmberPadCompanion

/// EP213: the tutor on camera. A lesson records the iPhone (Continuity Camera) as `camera.mp4` beside `lesson.mp4`, on
/// the same clock, video only; the camera is optional, so a missing, refused, silent, stalled or unplugged camera never
/// blocks, delays or changes the lesson's own recording. The camera is a synthetic solid-green picture
/// (`FakeCameras`), the microphone a synthetic tone; the encoders and files are real, in a temporary folder. No real
/// camera, recording or student media is used.
@MainActor
final class LessonCameraTests: XCTestCase {
    private var root: URL!

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ep213-camera-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func options() -> CompanionLessonModel.Options {
        var options = CompanionLessonModel.Options()
        options.root = root
        options.settings.width = 640
        options.settings.height = 360
        options.settings.fragmentInterval = 1
        options.camera.width = 640
        options.camera.height = 360
        options.camera.fragmentInterval = 1
        options.recoverAtLaunch = false
        options.asksAtLaunch = false
        options.watchSleep = false
        return options
    }

    private func lesson(_ cameras: FakeCameras, options custom: CompanionLessonModel.Options? = nil) -> CompanionLessonModel {
        CompanionLessonModel(options: custom ?? options(), microphones: FakeMicrophones(available: [FakeMicrophones.boya]),
                             cameras: cameras)
    }

    // MARK: Recording the camera

    /// The iPhone is picked over a USB camera and recorded beside the lesson: `camera.mp4` holds only a picture at the
    /// camera's size, starts where `lesson.json` says on the lesson's clock, and lasts as long as it says; the lesson's
    /// own file keeps its picture and the BOYA's sound.
    func testTheIPhoneIsRecordedBesideTheLessonOnTheSameClock() async throws {
        let cameras = FakeCameras(available: [FakeCameras.usb, FakeCameras.iPhone])
        let lesson = lesson(cameras)
        lesson.start()
        try await waitUntil { lesson.status.state == .recording }
        let folder = try XCTUnwrap(lesson.folder)
        try await waitUntil { lesson.status.cameraName == FakeCameras.iPhone.name }
        XCTAssertEqual(cameras.sources.map(\.candidate), [FakeCameras.iPhone], "the iPhone, not the USB camera")
        XCTAssertNil(lesson.status.warning)
        try await pause(2.5)
        await lesson.finish()

        let record = try LessonRecord.read(from: folder)
        XCTAssertEqual(record.status, .complete)
        XCTAssertEqual(record.files.map(\.name), ["lesson.mp4"])
        let camera = try XCTUnwrap(record.camera)
        XCTAssertEqual(camera.name, FakeCameras.iPhone.name)
        XCTAssertFalse(camera.centerStage, "Center Stage is off for a lesson")
        XCTAssertEqual([camera.codec, "\(camera.width)x\(camera.height)", "\(camera.frameRate)"], ["h264", "640x360", "30"])
        XCTAssertEqual(camera.files.map(\.name), ["camera.mp4"])
        let file = camera.files[0]
        let lessonEnd = try XCTUnwrap(record.files[0].endOffset)
        let cameraEnd = try XCTUnwrap(file.endOffset)
        XCTAssertGreaterThanOrEqual(file.startOffset, 0)
        XCTAssertLessThan(file.startOffset, 1.5, "the camera starts within moments of the lesson")
        XCTAssertLessThanOrEqual(cameraEnd, lessonEnd + 0.05)
        XCTAssertGreaterThan(cameraEnd, lessonEnd - 0.5, "the camera ran to End lesson")

        let asset = AVURLAsset(url: folder.appendingPathComponent("camera.mp4"))
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertTrue(audio.isEmpty, "the camera's file never holds sound")
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let video = try XCTUnwrap(videoTracks.first)
        let size = try await video.load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 640, height: 360))
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, cameraEnd - file.startOffset, accuracy: 0.1, "lesson.json places the file on the lesson's clock")
        let frames = try await video.load(.nominalFrameRate)
        XCTAssertGreaterThan(frames, 20, "about 30 frames a second")

        let lessonAsset = AVURLAsset(url: folder.appendingPathComponent("lesson.mp4"))
        let lessonAudio = try await lessonAsset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(lessonAudio.count, 1, "the lesson's sound is the BOYA's, as before")
    }

    /// No camera plugged in: the lesson records the presentation and the BOYA exactly as before, with no camera file
    /// and no camera key in `lesson.json`, and nothing warns.
    func testNoCameraRecordsTheLessonAsBefore() async throws {
        let cameras = FakeCameras(available: [])
        let lesson = lesson(cameras)
        lesson.start()
        try await waitUntil { lesson.status.state == .recording }
        let folder = try XCTUnwrap(lesson.folder)
        try await pause(1.5)
        XCTAssertNil(lesson.status.cameraName)
        XCTAssertNil(lesson.status.warning)
        await lesson.finish()

        let record = try LessonRecord.read(from: folder)
        XCTAssertEqual(record.status, .complete)
        XCTAssertNil(record.camera)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("lesson.json"))) as? [String: Any])
        XCTAssertNil(json["camera"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["lesson.json", "lesson.mp4"])
    }

    /// Camera access off, or never asked: the lesson starts and records without the camera; the camera is not opened,
    /// and macOS's dialog is never shown under a lesson.
    func testCameraAccessOffOrNotAskedNeverBlocksTheStart() async throws {
        for access in [PresentCameraReadiness.Access.off, .notAsked] {
            let cameras = FakeCameras(available: [FakeCameras.iPhone])
            cameras.access = access
            let lesson = lesson(cameras)
            lesson.start()
            try await waitUntil { lesson.status.state == .recording }
            let folder = try XCTUnwrap(lesson.folder)
            try await pause(1.2)
            XCTAssertTrue(cameras.sources.isEmpty, "\(access): the camera is not opened")
            XCTAssertEqual(cameras.requests, 0, "\(access): no dialog under a lesson")
            XCTAssertNil(lesson.status.warning)
            await lesson.finish()
            let record = try LessonRecord.read(from: folder)
            XCTAssertEqual(record.status, .complete, "\(access)")
            XCTAssertNil(record.camera, "\(access)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("camera.mp4").path))
        }
    }

    /// macOS taking its time to list the cameras never delays the start or the end: the lesson records at once, as it
    /// does with no camera, and ends at once, while the camera search is still waiting.
    func testAStalledCameraSearchNeverDelaysTheStartOrTheEnd() async throws {
        var options = options()
        options.cameraTimeout = 30
        let cameras = FakeCameras(available: [FakeCameras.iPhone])
        cameras.answerDelay = 10
        let lesson = lesson(cameras, options: options)
        let began = Date()
        lesson.start()
        try await waitUntil(timeout: 3) { lesson.status.state == .recording }
        XCTAssertLessThan(Date().timeIntervalSince(began), 2, "the start does not wait for the camera")
        let folder = try XCTUnwrap(lesson.folder)
        try await pause(1.5)
        XCTAssertTrue(cameras.sources.isEmpty, "the camera search is still waiting")
        let ending = Date()
        await lesson.finish()
        XCTAssertLessThan(Date().timeIntervalSince(ending), 5, "End lesson does not wait for the camera")
        let record = try LessonRecord.read(from: folder)
        XCTAssertEqual(record.status, .complete)
        XCTAssertNil(record.camera)
        let playable = await CompanionLessonModel.playable([folder.appendingPathComponent("lesson.mp4")])
        XCTAssertTrue(playable)
    }

    /// A camera that opens but never sends a frame, or that cannot be opened at all: the lesson records without it, no
    /// warning shows, and no camera file is left.
    func testACameraThatSendsNothingOrCannotOpenLeavesNoFileAndNoWarning() async throws {
        for failsToOpen in [false, true] {
            var options = options()
            options.cameraStartupLimit = 1.5
            let cameras = FakeCameras(available: [FakeCameras.iPhone])
            cameras.deliversFrames = false
            cameras.failsToOpen = failsToOpen
            let lesson = lesson(cameras, options: options)
            lesson.start()
            try await waitUntil { lesson.status.state == .recording }
            let folder = try XCTUnwrap(lesson.folder)
            let source = try await waitFor { cameras.sources.first }
            try await waitUntil(timeout: 5) { !source.isRunning && lesson.status.cameraName == nil }
            try await pause(0.5)
            XCTAssertNil(lesson.status.warning, "failsToOpen \(failsToOpen)")
            XCTAssertTrue(lesson.isRecording)
            await lesson.finish()
            let record = try LessonRecord.read(from: folder)
            XCTAssertEqual(record.status, .complete)
            XCTAssertNil(record.camera)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["lesson.json", "lesson.mp4"],
                           "failsToOpen \(failsToOpen)")
        }
    }

    /// The cable is pulled mid-lesson: the camera's file ends at its last frame (still the camera's picture, never
    /// black), the lesson goes on recording with no warning, and the camera picks up again in `camera-2.mp4` when it is
    /// plugged back in.
    func testAnUnpluggedCameraEndsItsFileAndTheLessonGoesOn() async throws {
        let cameras = FakeCameras(available: [FakeCameras.iPhone])
        let lesson = lesson(cameras)
        lesson.start()
        try await waitUntil { lesson.status.state == .recording }
        let folder = try XCTUnwrap(lesson.folder)
        try await waitUntil { lesson.status.cameraName != nil }
        try await pause(1.5)
        let first = try XCTUnwrap(cameras.sources.first)
        first.unplug()
        try await waitUntil { lesson.status.cameraName == nil }
        XCTAssertTrue(lesson.isRecording, "the lesson goes on")
        XCTAssertNil(lesson.status.warning, "the camera is optional: no warning")
        try await pause(2)
        // Plugged back in.
        cameras.onChange?()
        try await waitUntil { lesson.status.cameraName == FakeCameras.iPhone.name }
        try await pause(1.2)
        await lesson.finish()

        let record = try LessonRecord.read(from: folder)
        XCTAssertEqual(record.status, .complete)
        let camera = try XCTUnwrap(record.camera)
        XCTAssertEqual(camera.files.map(\.name), ["camera.mp4", "camera-2.mp4"])
        let lessonEnd = try XCTUnwrap(record.files[0].endOffset)
        let unplugged = try XCTUnwrap(camera.files[0].endOffset)
        XCTAssertLessThan(unplugged, lessonEnd - 2.5, "the first camera file ended when the cable was pulled")
        XCTAssertGreaterThan(camera.files[1].startOffset, unplugged + 1.5, "the second starts when it is plugged back in")

        let cut = AVURLAsset(url: folder.appendingPathComponent("camera.mp4"))
        let cutLength = try await cut.load(.duration).seconds
        XCTAssertEqual(cutLength, unplugged - camera.files[0].startOffset, accuracy: 0.1, "no picture after the cable was pulled")
        let last = try await frame(of: cut, at: max(0, cutLength - 0.05))
        XCTAssertGreaterThan(Self.greenShare(last), 0.9, "its last frame is the camera's picture, not black")
        let lessonLength = try await AVURLAsset(url: folder.appendingPathComponent("lesson.mp4")).load(.duration).seconds
        XCTAssertGreaterThan(lessonLength, cutLength + 2.5, "the lesson's file runs on past the camera")
        let again = try await AVURLAsset(url: folder.appendingPathComponent("camera-2.mp4")).load(.duration).seconds
        XCTAssertGreaterThan(again, 0.5)
    }

    // MARK: Retrying the camera (EP214)

    /// The camera freezes mid-lesson without macOS saying so (a wireless phone, still listed): its file ends at its last
    /// frame, still the camera's picture, and within about 30 s the camera is looked for again and picks up in
    /// `camera-2.mp4`, placed on the lesson's clock, with no warning at any point and no frame written for the freeze.
    /// Runs at the real 30 s.
    func testAStalledCameraStillListedResumesWithinAboutThirtySeconds() async throws {
        XCTAssertEqual(CompanionLessonModel.Options().cameraRetryInterval, 30)
        let cameras = FakeCameras(available: [FakeCameras.iPhone])
        let lesson = lesson(cameras)
        let statuses = Statuses()
        lesson.onStatus = { statuses.all.append($0) }
        lesson.start()
        try await waitUntil { lesson.status.state == .recording }
        let folder = try XCTUnwrap(lesson.folder)
        try await waitUntil { lesson.status.cameraName != nil }
        try await pause(1.5)
        let first = try XCTUnwrap(cameras.sources.first)
        first.stall()
        try await waitUntil { lesson.status.cameraName == nil }
        let closed = Date()
        XCTAssertTrue(lesson.isRecording, "the lesson goes on")
        try await waitUntil(timeout: 40) { lesson.status.cameraName == FakeCameras.iPhone.name }
        let back = Date().timeIntervalSince(closed)
        XCTAssertLessThan(back, 34, "picked up again within about 30 s")
        XCTAssertGreaterThan(back, 25, "by the retry, not by anything macOS said")
        XCTAssertEqual(cameras.sources.count, 2)
        try await pause(1.2)
        await lesson.finish()

        XCTAssertTrue(statuses.all.allSatisfy { $0.warning == nil }, "the camera is optional: no warning at any point")
        let record = try LessonRecord.read(from: folder)
        XCTAssertEqual(record.status, .complete)
        let camera = try XCTUnwrap(record.camera)
        XCTAssertEqual(camera.files.map(\.name), ["camera.mp4", "camera-2.mp4"])
        guard camera.files.count == 2 else { return }
        let frozen = try XCTUnwrap(camera.files[0].endOffset)
        let resumed = camera.files[1].startOffset
        XCTAssertGreaterThan(resumed, frozen + 25, "camera-2.mp4 starts on the lesson's clock where the camera came back")
        let resumedEnd = try XCTUnwrap(camera.files[1].endOffset)

        let cut = AVURLAsset(url: folder.appendingPathComponent("camera.mp4"))
        let cutLength = try await cut.load(.duration).seconds
        XCTAssertEqual(cutLength, frozen - camera.files[0].startOffset, accuracy: 0.1, "no frame is written for the freeze")
        let last = try await frame(of: cut, at: max(0, cutLength - 0.05))
        XCTAssertGreaterThan(Self.greenShare(last), 0.9, "its last frame is the camera's picture, not black")
        let again = AVURLAsset(url: folder.appendingPathComponent("camera-2.mp4"))
        let againLength = try await again.load(.duration).seconds
        XCTAssertEqual(againLength, resumedEnd - resumed, accuracy: 0.1)
        let firstAgain = try await frame(of: again, at: 0)
        XCTAssertGreaterThan(Self.greenShare(firstAgain), 0.9, "the next file starts on the camera's picture, not black")
        let lessonAsset = AVURLAsset(url: folder.appendingPathComponent("lesson.mp4"))
        let lessonLength = try await lessonAsset.load(.duration).seconds
        XCTAssertGreaterThan(lessonLength, resumedEnd - 0.5, "the lesson's file ran throughout")
        let lessonAudio = try await lessonAsset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(lessonAudio.count, 1, "the lesson's sound is the BOYA's, as before")
    }

    /// A lesson that never has a camera is retried quietly: the cameras are listed again every interval, and the lesson
    /// records as before, with no camera file, no camera key in `lesson.json` and no warning. With camera access off,
    /// nothing is retried at all.
    func testALessonWithNoCameraIsUnchangedByTheRetries() async throws {
        for access in [PresentCameraReadiness.Access.allowed, .off] {
            var options = options()
            options.cameraRetryInterval = 1
            let cameras = FakeCameras(available: [])
            cameras.access = access
            let lesson = lesson(cameras, options: options)
            let statuses = Statuses()
            lesson.onStatus = { statuses.all.append($0) }
            lesson.start()
            try await waitUntil { lesson.status.state == .recording }
            let folder = try XCTUnwrap(lesson.folder)
            try await pause(4.5)
            if access == .allowed {
                XCTAssertGreaterThanOrEqual(cameras.searches, 3, "the camera is looked for again")
            } else {
                XCTAssertEqual(cameras.searches, 0, "never retried while the camera is not allowed")
            }
            XCTAssertTrue(cameras.sources.isEmpty)
            await lesson.finish()
            XCTAssertTrue(statuses.all.allSatisfy { $0.warning == nil && $0.cameraName == nil }, "\(access)")
            let record = try LessonRecord.read(from: folder)
            XCTAssertEqual(record.status, .complete)
            XCTAssertNil(record.camera)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("lesson.json"))) as? [String: Any])
            XCTAssertNil(json["camera"])
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["lesson.json", "lesson.mp4"],
                           "\(access)")
        }
    }

    /// A phone that stays frozen: each retry opens it, gets nothing and closes it again, with no warning ever shown, no
    /// camera named and no camera file left; the lesson's own file records throughout.
    func testRetriesOfACameraThatStaysSilentWarnNothingAndLeaveNoFile() async throws {
        var options = options()
        options.cameraStartupLimit = 1
        options.cameraRetryInterval = 1
        let cameras = FakeCameras(available: [FakeCameras.iPhone])
        cameras.deliversFrames = false
        let lesson = lesson(cameras, options: options)
        let statuses = Statuses()
        lesson.onStatus = { statuses.all.append($0) }
        lesson.start()
        try await waitUntil { lesson.status.state == .recording }
        let folder = try XCTUnwrap(lesson.folder)
        try await waitUntil(timeout: 15) { cameras.sources.count >= 3 }
        XCTAssertTrue(cameras.sources.dropLast().allSatisfy { !$0.isRunning }, "each silent camera is closed before the next try")
        XCTAssertTrue(lesson.isRecording)
        await lesson.finish()
        XCTAssertTrue(statuses.all.allSatisfy { $0.warning == nil && $0.cameraName == nil }, "no warning, ever")
        XCTAssertEqual(Set(statuses.all.map(\.state)), [.recording, .idle], "the status changes only with the lesson")
        let record = try LessonRecord.read(from: folder)
        XCTAssertEqual(record.status, .complete)
        XCTAssertNil(record.camera)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["lesson.json", "lesson.mp4"])
        let playable = await CompanionLessonModel.playable([folder.appendingPathComponent("lesson.mp4")])
        XCTAssertTrue(playable)
    }

    /// Retries stop when the lesson ends: no search after End lesson, and a camera that turns up afterwards is never
    /// opened.
    func testRetriesStopWhenTheLessonEnds() async throws {
        var options = options()
        options.cameraRetryInterval = 1
        let cameras = FakeCameras(available: [])
        let lesson = lesson(cameras, options: options)
        lesson.start()
        try await waitUntil { lesson.status.state == .recording }
        let folder = try XCTUnwrap(lesson.folder)
        try await waitUntil(timeout: 6) { cameras.searches >= 2 }
        await lesson.finish()
        let searches = cameras.searches
        cameras.available = [FakeCameras.iPhone]
        try await pause(3)
        XCTAssertEqual(cameras.searches, searches, "no retry after End lesson")
        XCTAssertTrue(cameras.sources.isEmpty)
        XCTAssertNil(try LessonRecord.read(from: folder).camera)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("camera.mp4").path))
    }

    /// A camera search macOS never answers is not asked again on top of itself: the retry waits for that answer.
    func testARetryNeverPilesASearchOnOneMacOSHasNotAnswered() async throws {
        var options = options()
        options.cameraTimeout = 0.5
        options.cameraRetryInterval = 1
        let cameras = FakeCameras(available: [FakeCameras.iPhone])
        cameras.answerDelay = 6
        let lesson = lesson(cameras, options: options)
        lesson.start()
        try await waitUntil { lesson.status.state == .recording }
        try await pause(4)
        XCTAssertEqual(cameras.searches, 1, "one search at a time")
        XCTAssertTrue(cameras.sources.isEmpty)
        // Once macOS answers, the retries go on and find the camera.
        cameras.answerDelay = 0
        try await waitUntil(timeout: 8) { lesson.status.cameraName == FakeCameras.iPhone.name }
        XCTAssertNil(lesson.status.warning)
        await lesson.finish()
    }

    // MARK: Saying the camera is missing (EP230)

    /// No iPhone at the start, plugged in, pulled out and plugged in again: "No camera" is there at once each time the
    /// lesson has none, goes with the camera's first frame, and the lesson is one file that plays to its end.
    func testNoCameraIsSaidFromTheStartAndEachTimeTheCableIsPulled() async throws {
        let cameras = FakeCameras(available: [])
        let (lesson, statuses, folder) = try await recording(cameras)
        try await waitUntil(timeout: 1) { lesson.status.cameraMissing == true }
        try await pause(1.2)

        cameras.available = [FakeCameras.iPhone]
        cameras.onChange?()
        try await waitUntil { lesson.status.cameraName != nil }
        XCTAssertEqual(lesson.status.cameraMissing, false, "gone with the camera's first frame")
        try await pause(1.2)

        cameras.available = []
        try XCTUnwrap(cameras.sources.last).unplug()
        try await waitUntil(timeout: 1) { lesson.status.cameraMissing == true }
        XCTAssertNil(lesson.status.cameraName)
        try await pause(1.2)

        cameras.available = [FakeCameras.iPhone]
        cameras.onChange?()
        try await waitUntil { lesson.status.cameraName != nil }
        try await pause(1.2)
        await lesson.finish()

        XCTAssertEqual(changes(statuses), [false, true, false, true, false, nil], "each once, and nothing once the lesson ended")
        checkTheWordsAgree(statuses)
        XCTAssertTrue(statuses.all.allSatisfy { $0.warning == nil }, "never a warning")
        let record = try await checkOneFilePlaysToItsEnd(folder)
        XCTAssertEqual(record.camera?.files.map(\.name), ["camera.mp4", "camera-2.mp4"])
    }

    /// The camera freezes without macOS saying so: "No camera" from when it is closed until a retry's first frame. The
    /// retries that find it still frozen do not make the words blink.
    func testNoCameraIsSaidWhileAFrozenCameraIsRetriedAndGoesWhenItComesBack() async throws {
        var options = options()
        options.cameraRetryInterval = 1
        options.cameraStartupLimit = 1
        let cameras = FakeCameras(available: [FakeCameras.iPhone])
        let (lesson, statuses, folder) = try await recording(cameras, options: options)
        try await waitUntil { lesson.status.cameraName != nil }
        try await pause(1.2)
        cameras.deliversFrames = false
        try XCTUnwrap(cameras.sources.first).stall()
        try await waitUntil(timeout: 6) { lesson.status.cameraMissing == true }
        try await waitUntil(timeout: 15) { cameras.sources.count >= 3 }
        cameras.deliversFrames = true
        try await waitUntil(timeout: 10) { lesson.status.cameraName != nil }
        try await pause(1.2)
        await lesson.finish()

        XCTAssertEqual(changes(statuses), [false, true, false, nil], "said once, through every retry")
        checkTheWordsAgree(statuses)
        XCTAssertTrue(statuses.all.allSatisfy { $0.warning == nil })
        _ = try await checkOneFilePlaysToItsEnd(folder)
    }

    /// Camera access off, or never asked: said as soon as the lesson records.
    func testNoCameraIsSaidWhenAccessIsOff() async throws {
        for access in [PresentCameraReadiness.Access.off, .notAsked] {
            let cameras = FakeCameras(available: [FakeCameras.iPhone])
            cameras.access = access
            let (lesson, statuses, folder) = try await recording(cameras)
            XCTAssertEqual(lesson.status.cameraMissing, true, "\(access)")
            try await pause(1.5)
            await lesson.finish()
            XCTAssertEqual(changes(statuses), [false, true, nil], "\(access)")
            checkTheWordsAgree(statuses)
            _ = try await checkOneFilePlaysToItsEnd(folder)
        }
    }

    /// A camera slow to be listed and to send its first frame (a real iPhone took 2.7 s) never makes "No camera" show at
    /// the start; the Mac's menu says it is looking.
    func testNoCameraIsNeverSaidWhileTheCameraIsStillOpening() async throws {
        let cameras = FakeCameras(available: [FakeCameras.iPhone])
        cameras.answerDelay = 2
        cameras.firstFrameDelay = 2.5
        let (lesson, statuses, folder) = try await recording(cameras)
        XCTAssertEqual(CompanionLessonSection.cameraLine(lesson.status), "Looking for the camera…")
        try await waitUntil(timeout: 8) { lesson.status.cameraName != nil }
        try await pause(1.2)
        await lesson.finish()
        XCTAssertEqual(changes(statuses), [false, nil], "never said")
        _ = try await checkOneFilePlaysToItsEnd(folder)
    }

    /// A camera that opens and never sends a frame, one that cannot be opened, and a camera search macOS never answers:
    /// said once the recorder gives up on it, not before.
    func testNoCameraIsSaidOnceTheRecorderGivesUpOnTheFirstCamera() async throws {
        for reason in ["silent", "cannot open", "never listed"] {
            var options = options()
            options.cameraStartupLimit = 1.5
            options.cameraTimeout = 1
            let cameras = FakeCameras(available: [FakeCameras.iPhone])
            cameras.deliversFrames = reason != "silent"
            cameras.failsToOpen = reason == "cannot open"
            cameras.answerDelay = reason == "never listed" ? 10 : 0
            let (lesson, statuses, folder) = try await recording(cameras, options: options)
            if reason != "cannot open" {
                try await pause(0.4)
                XCTAssertEqual(lesson.status.cameraMissing, false, "\(reason): not given up on yet")
            }
            try await waitUntil(timeout: 5) { lesson.status.cameraMissing == true }
            try await pause(1)
            await lesson.finish()
            XCTAssertEqual(changes(statuses), [false, true, nil], reason)
            checkTheWordsAgree(statuses)
            _ = try await checkOneFilePlaysToItsEnd(folder)
        }
    }

    /// The Mac sleeping closes the camera and waking opens it again: not a missing camera.
    func testNoCameraIsNotSaidForTheMacsSleep() async throws {
        var options = options()
        options.watchSleep = true
        let cameras = FakeCameras(available: [FakeCameras.iPhone])
        let (lesson, statuses, folder) = try await recording(cameras, options: options)
        try await waitUntil { lesson.status.cameraName != nil }
        try await pause(1.2)
        let center = NSWorkspace.shared.notificationCenter
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        try await waitUntil { lesson.status.cameraName == nil }
        try await pause(0.5)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await waitUntil { lesson.status.cameraName != nil }
        try await pause(1.2)
        await lesson.finish()
        XCTAssertEqual(changes(statuses), [false, nil])
        let record = try LessonRecord.read(from: folder)
        XCTAssertEqual(record.status, .complete)
        XCTAssertEqual(record.camera?.files.count, 2)
    }

    /// No camera and a silent microphone together: the microphone's warning is exactly what it is with a camera, and
    /// both are said until the sound comes back.
    func testNoCameraLeavesTheMicrophonesWarningAsItIs() async throws {
        var options = options()
        options.warnAfter = 2
        let microphones = FakeMicrophones(available: [FakeMicrophones.boya])
        microphones.silences = [1..<5]
        let (lesson, statuses, folder) = try await recording(FakeCameras(available: []), options: options, microphones: microphones)
        try await waitUntil(timeout: 6) { lesson.status.warning != nil }
        XCTAssertEqual(lesson.status.warning, "Microphone silent")
        XCTAssertEqual(lesson.status.cameraMissing, true)
        try await waitUntil(timeout: 6) { lesson.status.warning == nil }
        XCTAssertEqual(lesson.status.cameraMissing, true, "the sound is back, the camera is not")
        try await pause(1)
        await lesson.finish()
        checkTheWordsAgree(statuses)
        _ = try await checkOneFilePlaysToItsEnd(folder)
    }

    /// Starts a lesson with `cameras`, keeping every status it sends from the start.
    private func recording(_ cameras: FakeCameras, options custom: CompanionLessonModel.Options? = nil,
                           microphones: FakeMicrophones? = nil) async throws -> (CompanionLessonModel, Statuses, URL) {
        let lesson = CompanionLessonModel(options: custom ?? options(),
                                          microphones: microphones ?? FakeMicrophones(available: [FakeMicrophones.boya]), cameras: cameras)
        let statuses = Statuses()
        lesson.onStatus = { statuses.all.append($0) }
        lesson.start()
        try await waitUntil { lesson.status.state == .recording }
        return (lesson, statuses, try XCTUnwrap(lesson.folder))
    }

    /// What `cameraMissing` said from when the lesson recorded, each change once.
    private func changes(_ statuses: Statuses) -> [Bool?] {
        statuses.all.drop { $0.state != .recording }.map(\.cameraMissing).reduce(into: []) { found, next in
            if found.isEmpty || found.last! != next { found.append(next) }
        }
    }

    /// The Mac's menu says "No camera" in exactly the statuses that make the iPad say it, and never beside a camera's name.
    private func checkTheWordsAgree(_ statuses: Statuses, line: UInt = #line) {
        for status in statuses.all where status.state == .recording {
            XCTAssertEqual(CompanionLessonSection.cameraLine(status).hasPrefix("No camera"), status.cameraMissing == true, line: line)
            XCTAssertFalse(status.cameraName != nil && status.cameraMissing == true, line: line)
        }
    }

    /// The lesson was never stopped, paused or restarted: one `lesson.mp4`, as long as the lesson, whose picture and
    /// sound both decode to their end.
    private func checkOneFilePlaysToItsEnd(_ folder: URL, line: UInt = #line) async throws -> LessonRecord {
        let record = try LessonRecord.read(from: folder)
        XCTAssertEqual(record.status, .complete, line: line)
        XCTAssertEqual(record.files.map(\.name), ["lesson.mp4"], "one file", line: line)
        let file = try XCTUnwrap(record.files.first)
        let length = try XCTUnwrap(file.endOffset) - file.startOffset
        let asset = AVURLAsset(url: folder.appendingPathComponent("lesson.mp4"))
        let reader = try AVAssetReader(asset: asset)
        for type in [AVMediaType.video, .audio] {
            let tracks = try await asset.loadTracks(withMediaType: type)
            let track = try XCTUnwrap(tracks.first, "\(type.rawValue)", line: line)
            let range = try await track.load(.timeRange)
            XCTAssertEqual(range.end.seconds, length, accuracy: 0.3, "\(type.rawValue) runs to the lesson's end", line: line)
            let settings: [String: Any] = type == .video
                ? [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA] : [AVFormatIDKey: kAudioFormatLinearPCM]
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            reader.add(output)
        }
        XCTAssertTrue(reader.startReading(), line: line)
        for output in reader.outputs { while output.copyNextSampleBuffer() != nil {} }
        XCTAssertEqual(reader.status, .completed, "every frame and sound decodes", line: line)
        return record
    }

    // MARK: Ready to teach

    /// Ready to teach hears which camera a lesson would record, whether macOS allows it, and the room an hour takes
    /// with it; a camera search that stalls never holds up the microphone's answer.
    func testReadinessSaysWhichCameraAndNeverWaitsForIt() async throws {
        var options = options()
        options.cameraTimeout = 1
        let cameras = FakeCameras(available: [FakeCameras.usb, FakeCameras.iPhone])
        let lesson = lesson(cameras, options: options)
        let plain = PresentLessonReadiness.bytesPerHour(videoBitRate: options.settings.videoBitRate,
                                                        audioBitRate: options.settings.audioBitRate)

        await lesson.refreshReadiness()
        XCTAssertEqual(lesson.readiness?.camera, PresentCameraReadiness(name: FakeCameras.iPhone.name, access: .allowed, centerStage: false))
        XCTAssertEqual(lesson.readiness?.bytesPerHour, PresentLessonReadiness.bytesPerHour(
            videoBitRate: options.settings.videoBitRate, audioBitRate: options.settings.audioBitRate,
            cameraBitRate: options.camera.bitRate))
        XCTAssertEqual(lesson.readiness?.preferredMic, FakeMicrophones.boya.name)

        cameras.available = []
        await lesson.refreshReadiness()
        XCTAssertEqual(lesson.readiness?.camera, PresentCameraReadiness(name: nil, access: .allowed, centerStage: false))
        XCTAssertEqual(lesson.readiness?.bytesPerHour, plain)

        cameras.available = [FakeCameras.iPhone]
        cameras.access = .off
        await lesson.refreshReadiness()
        XCTAssertEqual(lesson.readiness?.camera?.access, .off)
        XCTAssertEqual(lesson.readiness?.bytesPerHour, plain, "a camera that will not record takes no room")

        cameras.answerDelay = 10
        cameras.access = .allowed
        let asked = Date()
        await lesson.refreshReadiness()
        XCTAssertLessThan(Date().timeIntervalSince(asked), 3, "a stalled camera search is given up on")
        XCTAssertEqual(lesson.readiness?.camera?.access, .off, "the last answer is kept")
        XCTAssertEqual(lesson.readiness?.preferredMic, FakeMicrophones.boya.name)
    }

    /// The real camera source never opens a device on the caller's thread: `start` and `stop` return at once, and a
    /// camera that cannot be opened is reported, off the main thread, as disconnected. No real camera is opened.
    func testTheRealCameraSourceOpensOffTheMainThread() async throws {
        final class Events: @unchecked Sendable {
            let lock = NSLock()
            var count = 0
            var onMain = false
        }
        let events = Events()
        let source = CaptureVideoSource(candidate: .init(id: "ep213-no-such-camera", name: "No such camera", isContinuity: true,
                                                         supportsCenterStage: true))
        let began = Date()
        source.start(settings: .init(), onFrame: { _ in }, onEvent: { _ in
            events.lock.withLock {
                events.count += 1
                events.onMain = events.onMain || Thread.isMainThread
            }
        })
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.1, "start returns at once")
        try await waitUntil(timeout: 5) { events.lock.withLock { events.count } == 1 }
        XCTAssertFalse(events.lock.withLock { events.onMain })
        let stopping = Date()
        source.stop()
        XCTAssertLessThan(Date().timeIntervalSince(stopping), 0.1, "stop returns at once")
    }

    // MARK: Helpers

    /// Every status the lesson sent, as the iPad would see them.
    private final class Statuses {
        var all: [PresentLessonStatus] = []
    }

    private func frame(of asset: AVURLAsset, at seconds: Double) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
    }

    /// The share of pixels that are the synthetic camera's green.
    private static func greenShare(_ image: CGImage) -> Double {
        let width = 64, height = 36
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var green = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let (r, g, b) = (pixels[index], pixels[index + 1], pixels[index + 2])
            if g > 150, r < 90, b < 120 { green += 1 }
        }
        return Double(green) / Double(width * height)
    }

    private func pause(_ seconds: TimeInterval) async throws {
        try await Task.sleep(for: .milliseconds(Int(seconds * 1_000)))
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func waitFor<T>(timeout: TimeInterval = 5, _ value: () -> T?) async throws -> T {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let found = value() { return found }
            guard Date() < deadline else {
                XCTFail("timed out")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
