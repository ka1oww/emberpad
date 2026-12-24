import AppKit
import AVFoundation
import CoreAudio
import CoreMedia
import CoreVideo
import EmberSyncKit
import IOKit.pwr_mgt
import os
import SwiftUI

// Lesson recording (EP129). The Companion records a lesson from its own Present on Mac picture plus the BOYA
// microphone into one file on one clock, replacing Voice Memos and the iPad's screen recording. The teacher starts and
// ends it from the iPad (Start lesson and End lesson, sent over the Present link) or from the Companion's menu-bar
// window. What lands, and `lesson.json`, is the contract the video pipeline reads: see the README.
//
// The picture is drawn by a second, offscreen `PresentCanvasView` from the same PRESENT frames as the projector, never
// captured from the screen, so it holds only worksheet pages and ink. It follows `LessonPicture`: a Teacher copy is
// recorded only when the teacher flipped to it (EP181); otherwise the last frame recorded is held. Leaving the presentation
// on the Mac, the iPad turning Present off or the link dropping never stops a recording; only End lesson does, or
// quitting the Companion, which finishes the file first.
//
// EP134: nothing here may wait on Core Audio on the main thread. Opening a microphone (`AVCaptureSession.startRunning`)
// took 3 s with the BOYA, and on 16 Nov it did not return for over 90 s, freezing the Companion and its answers to the
// iPad. Devices are listed, opened and closed off the main thread; a file that cannot keep the lesson is noticed within
// seconds and said on both devices; and a lesson that saved no video never reads "complete".

/// The lesson recorder's log, for the next time a live lesson goes wrong: `log show --predicate 'category == "lesson"'`.
let lessonLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "EmberPadCompanion", category: "lesson")

// MARK: - Microphones

/// A microphone delivering audio for a lesson: 48 kHz interleaved float PCM in `LessonSegmentWriter`'s source format,
/// time-stamped on the host clock (`CMClockGetHostTimeClock`), the clock the picture uses.
protocol LessonAudioSource: AnyObject {
    var name: String { get }
    /// Returns at once: the device is opened off the main thread. One that cannot be opened reports `.disconnected`.
    /// `onSample` and `onEvent` are called on the source's own queue.
    func start(settings: LessonSegmentWriter.Settings, onSample: @escaping @Sendable (CMSampleBuffer) -> Void,
               onEvent: @escaping @Sendable (LessonAudioEvent) -> Void) throws
    /// Returns at once; nothing is delivered after it.
    func stop()
}

enum LessonAudioEvent: Sendable {
    /// The device was unplugged, or capture stopped by itself.
    case disconnected
}

/// The Mac's microphones, and the permission to record them. Listing them asks Core Audio, which can take long to
/// answer, so it is asked off the main thread and the recorder gives up after a few seconds.
protocol LessonMicrophoneSystem: AnyObject {
    func candidates() async -> [LessonMicrophone.Candidate]
    /// The channels the microphone delivers, 1 or 2; the lesson keeps them as they are.
    func channels(of candidate: LessonMicrophone.Candidate) async -> Int
    /// macOS's microphone permission (EP137).
    var permission: LessonMicrophoneAccess.Permission { get }
    /// Shows macOS's dialog if it was never answered; false when access is off.
    func requestAccess() async -> Bool
    /// A source for `candidate`. It touches no device until it starts.
    func makeSource(_ candidate: LessonMicrophone.Candidate) throws -> LessonAudioSource
    /// Called on the main thread when a microphone is plugged in or out.
    var onChange: (() -> Void)? { get set }
}

enum LessonAudioFailure: Error, LocalizedError {
    case deviceGone(String)
    case cannotCapture(String)

    var errorDescription: String? {
        switch self {
        case .deviceGone(let name): "\(name) is no longer connected."
        case .cannotCapture(let name): "Could not record from \(name)."
        }
    }
}

/// The real microphones, through AVFoundation. The BOYA is picked by name (`LessonMicrophone`), whatever the Mac's
/// default input is; its audio is taken unprocessed at 48 kHz.
final class CaptureMicrophones: LessonMicrophoneSystem {
    var onChange: (() -> Void)?
    private var observers: [NSObjectProtocol] = []

    init() {
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard (note.object as? AVCaptureDevice)?.hasMediaType(.audio) == true else { return }
                self?.onChange?()
            })
        }
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    /// Core Audio's answer, off the main thread.
    private static func offMain<T>(_ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }

    func candidates() async -> [LessonMicrophone.Candidate] {
        await Self.offMain {
            AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices.map { device in
                LessonMicrophone.Candidate(id: device.uniqueID, name: device.localizedName,
                                           isBuiltIn: device.transportType == Int32(bitPattern: kAudioDeviceTransportTypeBuiltIn))
            }
        }
    }

    func channels(of candidate: LessonMicrophone.Candidate) async -> Int {
        await Self.offMain {
            guard let device = AVCaptureDevice(uniqueID: candidate.id),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(device.activeFormat.formatDescription)?.pointee
            else { return 1 }
            return max(1, min(2, Int(asbd.mChannelsPerFrame)))
        }
    }

    var permission: LessonMicrophoneAccess.Permission {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .authorized
        case .notDetermined: .notDetermined
        default: .denied
        }
    }

    func requestAccess() async -> Bool {
        switch permission {
        case .authorized: true
        case .denied: false
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .audio)
        }
    }

    func makeSource(_ candidate: LessonMicrophone.Candidate) throws -> LessonAudioSource {
        CaptureAudioSource(candidate: candidate)
    }
}

/// One microphone through an `AVCaptureSession`. The output converts nothing but the sample layout: the writer's
/// interleaved float at the writer's rate, which for the BOYA is its own 48 kHz. No gain, gating or noise reduction is
/// applied in-app; the input level is the one set for the device in macOS.
///
/// The session is configured, started and stopped on `sessionQueue`, never on the caller's thread (EP134):
/// `startRunning` waits for Core Audio to open the device, and on 16 Nov it did not return for over 90 s, freezing the
/// Companion.
final class CaptureAudioSource: NSObject, LessonAudioSource, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    /// Every lesson microphone's session work, in order: a stop always runs after its start.
    static let sessionQueue = DispatchQueue(label: "EmberPadCompanion.lesson.capture", qos: .userInitiated)

    let candidate: LessonMicrophone.Candidate
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let queue = DispatchQueue(label: "EmberPadCompanion.lesson.audio", qos: .userInitiated)
    private let lock = NSLock()
    /// Set from `start` until `stop`; nothing is delivered without them.
    private var onSample: (@Sendable (CMSampleBuffer) -> Void)?
    private var onEvent: (@Sendable (LessonAudioEvent) -> Void)?
    /// Touched on `sessionQueue` only.
    private var observers: [NSObjectProtocol] = []

    init(candidate: LessonMicrophone.Candidate) {
        self.candidate = candidate
    }

    var name: String { candidate.name }

    func start(settings: LessonSegmentWriter.Settings, onSample: @escaping @Sendable (CMSampleBuffer) -> Void,
               onEvent: @escaping @Sendable (LessonAudioEvent) -> Void) {
        lock.withLock {
            self.onSample = onSample
            self.onEvent = onEvent
        }
        let audioSettings = LessonSegmentWriter.sourceAudioSettings(settings)
        Self.sessionQueue.async { [self] in
            guard lock.withLock({ self.onSample != nil }) else { return }
            do {
                try open(audioSettings)
            } catch {
                lessonLog.error("Microphone \(self.candidate.name, privacy: .public) could not be opened: \(error.localizedDescription, privacy: .public)")
                report(.disconnected)
            }
        }
    }

    /// On `sessionQueue`: opens the device and starts capture. This is the call that can wait on Core Audio.
    private func open(_ audioSettings: [String: Any]) throws {
        guard let device = AVCaptureDevice(uniqueID: candidate.id) else { throw LessonAudioFailure.deviceGone(candidate.name) }
        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        guard session.canAddInput(input), session.canAddOutput(output) else {
            session.commitConfiguration()
            throw LessonAudioFailure.cannotCapture(device.localizedName)
        }
        session.addInput(input)
        output.audioSettings = audioSettings
        output.setSampleBufferDelegate(self, queue: queue)
        session.addOutput(output)
        session.commitConfiguration()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: device, queue: nil) { [weak self] _ in
            self?.report(.disconnected)
        })
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] _ in
            self?.report(.disconnected)
        })
        let began = Date()
        session.startRunning()
        // macOS's microphone mode (Control Center): Voice Isolation would suppress soft speech; Standard keeps it.
        lessonLog.info("Microphone \(device.localizedName, privacy: .public) opened in \(Date().timeIntervalSince(began), format: .fixed(precision: 1)) s, mode \(AVCaptureDevice.activeMicrophoneMode.rawValue)")
    }

    private func report(_ event: LessonAudioEvent) {
        lock.withLock { onEvent }?(event)
    }

    func stop() {
        lock.withLock {
            onSample = nil
            onEvent = nil
        }
        Self.sessionQueue.async { [self] in
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers = []
            output.setSampleBufferDelegate(nil, queue: nil)
            session.stopRunning()
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let onSample = lock.withLock({ self.onSample }) else { return }
        // Bring the time onto the host clock, the picture's clock.
        let host = CMClockGetHostTimeClock()
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard let clock = session.synchronizationClock, !CFEqual(clock, host) else {
            onSample(sampleBuffer)
            return
        }
        var timing = CMSampleTimingInfo(duration: CMSampleBufferGetDuration(sampleBuffer),
                                        presentationTimeStamp: CMSyncConvertTime(time, from: clock, to: host),
                                        decodeTimeStamp: .invalid)
        var retimed: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sampleBuffer, sampleTimingEntryCount: 1,
                                              sampleTimingArray: &timing, sampleBufferOut: &retimed)
        if let retimed { onSample(retimed) }
    }
}

// MARK: - Recorder

/// Whichever of an answer and its time limit came first, on the main actor.
@MainActor
private final class AnsweredOnce {
    var done = false
}

/// Where the audio callback hands audio to the current video file, and what it heard, for the health check.
/// Shared between the microphone's queue and the main thread.
final class LessonAudioSink: @unchecked Sendable {
    private let lock = NSLock()
    private var writer: LessonSegmentWriter?
    private var lastBuffer: CMTime?
    private var lastSound: CMTime?
    private var peak: Float = 0
    private var received = false
    private var finder = LessonDropoutFinder()
    private var dropouts: [LessonDropoutFinder.Dropout] = []

    func use(_ writer: LessonSegmentWriter?) { lock.withLock { self.writer = writer } }

    func take(_ sample: CMSampleBuffer) {
        let level = lessonAudioLevel(sample)
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        let start = time.seconds
        let rate = CMSampleBufferGetFormatDescription(sample)?.audioStreamBasicDescription?.mSampleRate ?? 0
        // A buffer without a proper time or rate is still recorded, but no dropout is measured with it.
        let measurable = time.isNumeric && rate > 0
        let sound = measurable ? level.sound.map { start + Double($0.lowerBound) / rate...start + Double($0.upperBound + 1) / rate } : nil
        let end = measurable ? start + Double(CMSampleBufferGetNumSamples(sample)) / rate : start
        let writer = lock.withLock {
            lastBuffer = time
            received = true
            if level.sound != nil { lastSound = time }
            peak = max(peak, level.peak)
            if measurable, let dropout = finder.heard(from: start, to: end, sound: sound) { dropouts.append(dropout) }
            return self.writer
        }
        writer?.appendAudio(sample)
    }

    /// What arrived since the last call: the latest buffer's time, the latest buffer with sound and the loudest peak.
    func drain() -> (buffer: CMTime, sound: CMTime?, peak: Float)? {
        lock.withLock {
            defer {
                received = false
                lastSound = nil
                peak = 0
            }
            guard received, let lastBuffer else { return nil }
            return (lastBuffer, lastSound, peak)
        }
    }

    /// A microphone starts (the lesson's first, one plugged in again, or after a sleep): the time without one, and the
    /// silence it sends before its first sound, are no dropout.
    func microphoneStarts() { lock.withLock { finder = LessonDropoutFinder() } }

    /// The dropouts that ended since the last call, in seconds on the host clock.
    func takeDropouts() -> [LessonDropoutFinder.Dropout] {
        lock.withLock {
            defer { dropouts = [] }
            return dropouts
        }
    }

    /// The latest audio buffer's time, for filling silence while none arrives.
    var latest: CMTime? { lock.withLock { lastBuffer } }
}

/// The lesson recording on the Mac: its state for the menu and the iPad, and while it records, the picture, the
/// microphone, the video files and `lesson.json`.
@MainActor
final class CompanionLessonModel: ObservableObject {
    struct Options {
        var root = LessonFolder.defaultRoot
        var settings = LessonSegmentWriter.Settings()
        var maxFrameRate = 30
        /// A frame is written at least this often while the picture is still.
        var keepAlive: TimeInterval = 1
        var warnAfter = LessonAudioHealth.warnAfter
        /// A microphone that sends nothing at all after starting is warned about after this.
        var startupLimit = LessonAudioHealth.startupLimit
        /// How long Start lesson waits for macOS to list the microphones before saying it cannot record.
        var microphoneTimeout: TimeInterval = 5
        /// When a lesson's first file fails before the encoder takes any sound, the next file uses this AAC rate, which
        /// the encoder takes for mono and stereo at 44.1 and 48 kHz. Nil keeps the rate (a test of an encoder that
        /// never starts).
        var safeAudioBitRate: Int? = LessonAudioBitRate.safe
        var checkpointInterval: TimeInterval = 5
        var timeZone = TimeZone.current
        /// Close lessons a crash left open, at launch; never in a test run, which must not touch the real folder.
        var recoverAtLaunch = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
        /// Ask for microphone access at launch if macOS never asked (EP137); never in a test run.
        var asksAtLaunch = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
        var watchSleep = true
        /// Test seam: how long the GPU's frames take to land, as on a slow GPU. Nil in production.
        var frameCompletionDelay: TimeInterval?
        /// How long ending a file waits for the frames still on the GPU before dropping them.
        var frameDrainLimit: TimeInterval = 1
        /// Test seam: false runs no frame timer, and the test ticks the recorder itself with `tick(at:)`, at the times
        /// it chooses, so a slow machine's late timer cannot merge frames. True in production.
        var ticksByTimer = true
        /// EP213: how the camera beside the presentation is recorded.
        var camera = LessonCameraSettings()
        /// EP213: how long the camera search may take before the lesson goes on without a camera (it never holds the start).
        var cameraTimeout: TimeInterval = 5
        /// EP213: a camera that has sent no frame this long after opening is closed, and one that stops sending for
        /// `cameraStallLimit` (its cable pulled without macOS saying so): its file ends at its last frame.
        var cameraStartupLimit: TimeInterval = 20
        var cameraStallLimit: TimeInterval = 3
        /// EP214: while a lesson records with no camera (none found, unplugged, or closed for sending nothing, as when
        /// a wireless phone freezes and macOS never says so), the camera is looked for again this often.
        var cameraRetryInterval: TimeInterval = 30
    }

    /// The recording as the iPad and the menu show it.
    @Published private(set) var status = PresentLessonStatus.idle {
        didSet { if status != oldValue { onStatus?(status) } }
    }
    /// The lesson being recorded, while it records.
    @Published private(set) var folder: URL?
    /// The lesson recorded last, for **Show recordings**.
    @Published private(set) var lastLesson: URL?
    /// Closed at launch after a crash.
    @Published private(set) var recovered: [URL] = []
    /// Sent to the iPad through `PresentHost.setLessonStatus`.
    var onStatus: ((PresentLessonStatus) -> Void)? {
        didSet { onStatus?(status) }
    }

    let options: Options
    private var microphones: LessonMicrophoneSystem
    /// EP213: the cameras the lesson may record beside the presentation; optional, and never waited for.
    private var cameras: LessonCameraSystem
    /// When to show macOS's microphone dialog: at launch, and never first under a presentation (EP137).
    private let access: LessonMicrophoneGate
    private let hostClock = CMClockGetHostTimeClock()
    /// Every scene the link host has, by when the iPad captured it: the recording draws from it (EP211). Fed by
    /// `CompanionPresentModel` on the host's queue.
    nonisolated let replay = PresentReplay()
    /// How far behind the iPad the recording draws, and so how much earlier than now each frame is stamped (EP211).
    private static let replayDelay = CMTime(seconds: PresentReplay.delay, preferredTimescale: 1_000_000_000)
    private var recording: Recording?
    private var starting = false
    private var handled: UUID?
    private var endWhileStarting: UUID?
    private var scene: PresentScene?
    private var presenting = PresentHost.Status.off
    /// EP189: the Mac's last word on whether it is ready to record, carried on every status for Ready to teach.
    private(set) var readiness: PresentLessonReadiness?
    /// EP189: refreshes `readiness` while the iPad presents, so a BOYA plugged in or space freed shows within seconds.
    private var readinessWatch: Task<Void, Never>?
    static let readinessInterval: TimeInterval = 10
    private var sleepObservers: [NSObjectProtocol] = []

    /// A file that has not grown for this long, or a track not taken for `mediaLimit`, is not keeping the lesson.
    private var dataLimit: TimeInterval { options.settings.fragmentInterval * 2 + 2 }
    private static let mediaLimit: TimeInterval = 4
    /// How often `check` runs while a lesson records.
    private static let checkInterval: TimeInterval = 1
    /// The wait before trying a new file again, after `failures` failed in a row: 2, 4, 8, 16, then every 30 s.
    static func retryDelay(after failures: Int) -> TimeInterval { min(30, pow(2, Double(max(1, failures)))) }

    /// Every file tried this lesson, kept or not, for tests: a failing encoder must not spin a new file each second.
    private(set) var fileAttempts = 0

    /// The frames of one file that are on the GPU and not yet appended. Ending the file waits for them, off the main thread.
    private final class FramesInFlight: @unchecked Sendable {
        private let group = DispatchGroup()
        private let lock = NSLock()
        private var count = 0
        /// Frames handed to the GPU that have not yet landed, failed or been dropped.
        var pending: Int { lock.lock(); defer { lock.unlock() }; return count }
        func enter() { lock.lock(); count += 1; lock.unlock(); group.enter() }
        func leave() { lock.lock(); count -= 1; lock.unlock(); group.leave() }
        /// Returns once every frame has landed, or after `limit`, when the rest are dropped.
        func drained(within limit: TimeInterval) async {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async { [group] in
                    _ = group.wait(timeout: .now() + limit)
                    done.resume()
                }
            }
        }
    }

    /// Everything one lesson holds while it records.
    private final class Recording {
        let folder: URL
        let hostStart: CMTime
        let dateStart: Date
        let candidate: LessonMicrophone.Candidate
        let channels: Int
        var settings: LessonSegmentWriter.Settings
        var log: LessonLog
        var writer: LessonSegmentWriter?
        /// The frames of `writer` still on the GPU; a new one for each file.
        var flight = FramesInFlight()
        var segment = 0
        /// The current file: where it starts, its bytes on disk, when they last grew, and whether it has proved itself.
        var segmentStart: CMTime
        var segmentBytes = 0
        var segmentGrewAt: CMTime
        var segmentProven = false
        /// Files that failed in a row, and when the next one may be tried.
        var failures = 0
        var retryAt: CMTime?
        /// The last check, to tell a held-up main thread from a file that stopped.
        var lastCheck: CMTime?
        /// A file of this lesson has saved media.
        var anyProven = false
        var source: LessonAudioSource?
        var sourceDisconnected = false
        let sink = LessonAudioSink()
        var health: LessonAudioHealth
        /// Warnings from before the Mac slept; the health check starts again on waking.
        var earlierEpisodes: [LessonAudioHealth.Episode] = []
        /// Stretches when no video was saved; the last is open until a new file has bytes on disk.
        var writeFailures: [LessonAudioHealth.Episode] = []
        var picture = LessonPicture()
        var lastChoice: LessonPicture.Choice?
        let canvas: PresentCanvasView
        /// Draws the canvas on the GPU (EP141); without one, the canvas draws itself on the CPU, far slower.
        let renderer: PresentFrameRenderer?
        var dirty = true
        /// The papers the canvas was last prepared with (see `prepare`).
        var preparedPapers: [String] = []
        /// The first pixel buffer and copy have been made (see `prepare`).
        var warmed = false
        /// A paper arrived since the last timed frame.
        var paperChanged = false
        /// The last frame drawn is still moving to where the iPad's picture is (EP141): the next is drawn afresh.
        var moving = false
        var lastFrame: CVPixelBuffer?
        var lastFrameTime: CMTime?
        /// The time the last frame was drawn for, landed or still on the GPU (EP211): the next is drawn for a later one.
        var lastStamp: CMTime?
        /// What the replay showed at the last frame drawn (EP211).
        var lastMark: PresentReplay.Mark?
        var document: PresentLessonDocument??
        var lastCheckpoint: CMTime
        var frameTimer: Timer?
        var healthTimer: Timer?
        var powerAssertion: IOPMAssertionID?
        var sleeping = false
        /// The warning while the microphone is not allowed: the lesson records its picture and silence (EP137).
        var noAccess: String?
        /// EP213: the camera recording beside the presentation, while one is.
        var camera: CameraTrack?
        /// EP213: the camera search is running (off the main thread).
        var cameraStarting = false
        /// EP230: the lesson has no camera and says so (`PresentLessonStatus.cameraMissing`). False from the start until
        /// the first camera is known not to record, and from a camera's first frame; a retry leaves it as it is.
        var cameraMissing = false
        /// EP213: camera files that saved frames this lesson; the next is `camera-<n+1>.mp4`.
        var cameraSegment = 0
        /// EP213: camera files still being finished, waited for at End lesson.
        var cameraFinishing: [Task<Void, Never>] = []
        /// EP214: since when the lesson has had no camera and none is being looked for; the next retry is
        /// `cameraRetryInterval` after it.
        var cameraIdleSince: CMTime?
        /// EP214: retries so far this lesson, for the log.
        var cameraRetries = 0
        /// EP214: camera searches macOS has not answered yet (an answer given up on still runs); none is retried on top.
        var cameraSearches = 0

        init(folder: URL, hostStart: CMTime, dateStart: Date, candidate: LessonMicrophone.Candidate, channels: Int,
             settings: LessonSegmentWriter.Settings, log: LessonLog, health: LessonAudioHealth,
             completionDelay: TimeInterval? = nil) {
            self.folder = folder
            self.hostStart = hostStart
            self.dateStart = dateStart
            self.candidate = candidate
            self.channels = channels
            self.settings = settings
            self.log = log
            self.health = health
            lastCheckpoint = hostStart
            segmentStart = hostStart
            segmentGrewAt = hostStart
            canvas = PresentCanvasView(frame: CGRect(x: 0, y: 0, width: settings.width, height: settings.height))
            canvas.showsStatusDot = false
            canvas.scaleOverride = 1
            // Scrolling plays back as on the projector, so the recording keeps what the class saw (EP141).
            canvas.smoothsMotion = true
            renderer = canvas.layer.flatMap { PresentFrameRenderer(layer: $0, width: settings.width, height: settings.height) }
            renderer?.completionDelay = completionDelay
        }

        var episodes: [LessonAudioHealth.Episode] { earlierEpisodes + writeFailures + health.episodes }
    }

    /// EP213: one camera file while it records: its source, its writer and the name it saves under.
    final class CameraTrack: @unchecked Sendable {
        let candidate: LessonCamera.Candidate
        let source: LessonVideoSource
        let writer: LessonCameraWriter
        let name: String
        /// When it was opened, on the host clock, for `cameraStartupLimit`.
        let openedAt: CMTime
        /// Its first frame is in `lesson.json`. Main thread only.
        var logged = false

        init(candidate: LessonCamera.Candidate, source: LessonVideoSource, writer: LessonCameraWriter, name: String, openedAt: CMTime) {
            self.candidate = candidate
            self.source = source
            self.writer = writer
            self.name = name
            self.openedAt = openedAt
        }
    }

    init(options: Options = Options(), microphones: LessonMicrophoneSystem? = nil, cameras: LessonCameraSystem? = nil) {
        self.options = options
        self.microphones = microphones ?? Self.defaultMicrophones()
        self.cameras = cameras ?? Self.defaultCameras()
        access = LessonMicrophoneGate(authorizer: MicrophonePermission(self.microphones))
        self.microphones.onChange = { [weak self] in self?.microphonesChanged() }
        self.cameras.onChange = { [weak self] in self?.camerasChanged() }
        access.onLateAnswer = { [weak self] in self?.accessAnswered($0) }
        if options.asksAtLaunch {
            let access = access
            Task { await access.launched() }
            // EP213: the camera is asked for at launch too, never under a lesson; until it is allowed, lessons record
            // without it.
            if self.cameras.access == .notAsked {
                let cameras = self.cameras
                Task { _ = await cameras.requestAccess() }
            }
        }
        if options.recoverAtLaunch { recovered = LessonRecovery.recover(in: options.root) }
        if options.watchSleep {
            let center = NSWorkspace.shared.notificationCenter
            sleepObservers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.willSleep() }
            })
            sleepObservers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.didWake() }
            })
        }
    }

    private static func defaultMicrophones() -> LessonMicrophoneSystem {
#if DEBUG
        if let fake = FakeMicrophones.fromLaunchArguments() { return fake }
#endif
        return CaptureMicrophones()
    }

    private static func defaultCameras() -> LessonCameraSystem {
#if DEBUG
        if let fake = FakeCameras.fromLaunchArguments() { return fake }
#endif
        // A test run never opens a real camera unless it brings its own.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return NoCameras() }
        return CaptureCameras()
    }

    var isRecording: Bool { recording != nil }

    /// The longest the recorder's own work for one frame (drawing it and saving it) has held the main thread. The tests
    /// read it; unlike the gaps on the run loop, it does not count time the machine gave other programs.
    private(set) var longestFrameWork: TimeInterval = 0
    /// Where the longest frame's time went, in ms, and whether it was the first frame or followed a paper change.
    private(set) var longestFrameBreakdown = ""
    private var framesTimed = 0

    /// The presentation window was shown or closed on the Mac. macOS draws its microphone dialog under it.
    func presentationShown(_ shown: Bool) {
        access.setPresenting(shown)
    }

    // MARK: Commands

    /// The teacher's Start or End lesson from the iPad.
    func handle(_ command: PresentLessonCommand) {
        guard command.id != handled else { return }
        perform(command.action, id: command.id, origin: .ipad)
    }

    /// **Start lesson** in the Companion's menu.
    func start() { perform(.start, id: UUID(), origin: .mac) }
    /// **Record with built-in mic anyway**, after the Companion said the BOYA is not connected.
    func startWithBuiltInMic() { perform(.startWithBuiltInMic, id: UUID(), origin: .mac) }
    /// **End lesson** in the Companion's menu.
    func end() { perform(.end, id: UUID(), origin: .mac) }

    private func perform(_ action: PresentLessonCommand.Action, id: UUID, origin: LessonRecord.Origin) {
        if action == .end, recording == nil, starting {
            endWhileStarting = id
            return
        }
        handled = id
        switch action {
        case .end:
            if recording != nil {
                Task { await finish() }
            } else {
                setStatus(.idle)
            }
        case .start, .startWithBuiltInMic:
            endWhileStarting = nil
            guard recording == nil, !starting else { return setStatus(status) }
            begin(allowBuiltIn: action == .startWithBuiltInMic, origin: origin)
        }
    }

    private func setStatus(_ new: PresentLessonStatus) {
        var new = new
        new.handledCommand = handled
        new.readiness = readiness
        new.cameraName = new.state == .recording ? recording?.camera.flatMap { $0.logged ? $0.candidate.name : nil } : nil
        new.cameraMissing = new.state == .recording ? recording?.cameraMissing : nil
        status = new
    }

    // MARK: Ready to teach (EP189)

    /// Works out whether the Mac is ready to record: the BOYA, macOS's permission and the room for recordings, asking
    /// Core Audio off the main thread. A Mac that does not list its microphones in time keeps its last answer.
    func refreshReadiness() async {
        let microphones = self.microphones
        // EP213: the camera is looked for alongside, and never holds up the microphone's answer for long.
        let camera = Task { await self.cameraReadiness() }
        guard let candidates = await answer(within: options.microphoneTimeout, { await microphones.candidates() }) else { return }
        let root = options.root
        let free = await Task.detached(priority: .utility) { LessonRoom.freeBytes(at: root) }.value
        let access: PresentLessonReadiness.MicAccess = switch microphones.permission {
        case .authorized: .allowed
        case .notDetermined: .notAsked
        case .denied: .off
        }
        let cameraReady = await camera.value
        let recordsCamera = cameraReady?.name != nil && cameraReady?.access == .allowed
        let ready = PresentLessonReadiness(
            preferredMic: candidates.first { LessonMicrophone.isPreferred($0.name) }?.name,
            hasBuiltInMic: candidates.contains(where: \.isBuiltIn), micAccess: access, freeBytes: free,
            bytesPerHour: PresentLessonReadiness.bytesPerHour(videoBitRate: options.settings.videoBitRate,
                                                              audioBitRate: options.settings.audioBitRate,
                                                              cameraBitRate: recordsCamera ? options.camera.bitRate : 0),
            camera: cameraReady)
        guard ready != readiness else { return }
        readiness = ready
        var new = status
        new.readiness = ready
        status = new
    }

    /// EP213: the camera a lesson would record, and macOS's permission for it; the last answer when the cameras are not
    /// listed within `cameraTimeout`.
    private func cameraReadiness() async -> PresentCameraReadiness? {
        let cameras = self.cameras
        let access = cameras.access
        guard let found = await answer(within: options.cameraTimeout, { await cameras.candidates() }) else { return readiness?.camera }
        let chosen = LessonCamera.choose(from: found)
        return PresentCameraReadiness(name: chosen?.name, access: access, centerStage: false)
    }

    /// While the iPad presents, and no lesson records or starts, `readiness` is refreshed every `readinessInterval`.
    private func watchReadiness(_ on: Bool) {
        readinessWatch?.cancel()
        readinessWatch = nil
        guard on else { return }
        readinessWatch = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    guard let model = self else { return }
                    if model.recording == nil, !model.starting { await model.refreshReadiness() }
                }
                try? await Task.sleep(nanoseconds: UInt64(Self.readinessInterval * 1_000_000_000))
            }
        }
    }

    // MARK: Starting

    /// Finds the microphone, asks for access and starts. Every step that asks macOS waits off the main thread, and a
    /// Mac that does not list its microphones within `microphoneTimeout` gets a clear failure rather than no answer.
    private func begin(allowBuiltIn: Bool, origin: LessonRecord.Origin) {
        starting = true
        Task {
            defer { starting = false }
            let microphones = self.microphones
            let notAnswering = PresentLessonStatus(state: .failed, message:
                "The Mac's sound system is not answering, so nothing is recording. Try Start lesson again; if it keeps happening, restart the Mac.")
            let candidates = await answer(within: options.microphoneTimeout) { await microphones.candidates() }
            if cancelledByEnd() { return }
            guard let candidates else {
                lessonLog.error("Start lesson: the microphones were not listed within \(self.options.microphoneTimeout) s")
                return setStatus(notAnswering)
            }
            let candidate: LessonMicrophone.Candidate, fallback: Bool
            switch LessonMicrophone.choose(from: candidates, allowBuiltIn: allowBuiltIn) {
            case .askFirst:
                return setStatus(PresentLessonStatus(state: .needsMicChoice, message: "The \(LessonMicrophone.preferredName) microphone is not connected."))
            case .none:
                return setStatus(PresentLessonStatus(state: .failed, message: "No microphone found on the Mac."))
            case .preferred(let preferred): (candidate, fallback) = (preferred, false)
            case .builtIn(let builtIn): (candidate, fallback) = (builtIn, true)
            }
            // EP137: never a first dialog under the presentation; without an answer yet the picture records alone.
            let decision = await access.start()
            if cancelledByEnd() { return access.lessonEnded() }
            guard decision != .refuse else {
                return setStatus(PresentLessonStatus(state: .failed, message: LessonMicrophoneAccess.offMessage))
            }
            let channels = await answer(within: options.microphoneTimeout) { await microphones.channels(of: candidate) }
            if cancelledByEnd() { return access.lessonEnded() }
            guard let channels else {
                access.lessonEnded()
                return setStatus(notAnswering)
            }
            do {
                try start(candidate, channels: channels, fallback: fallback, origin: origin, withSound: decision == .record)
            } catch {
                access.lessonEnded()
                lessonLog.error("Start lesson failed: \(error.localizedDescription, privacy: .public)")
                setStatus(PresentLessonStatus(state: .failed, message: "Could not start recording: \(error.localizedDescription)"))
            }
        }
    }

    /// An End lesson came while the start was waiting: nothing records, and the End is answered now.
    private func cancelledByEnd() -> Bool {
        guard let end = endWhileStarting else { return false }
        endWhileStarting = nil
        handled = end
        setStatus(.idle)
        return true
    }

    /// `work`'s answer, or nil when it has not come within `seconds`; the work is left to finish on its own.
    private func answer<T>(within seconds: TimeInterval, _ work: @escaping @MainActor () async -> T) async -> T? {
        let once = AnsweredOnce()
        return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            Task { @MainActor in
                let value = await work()
                guard !once.done else { return }
                once.done = true
                continuation.resume(returning: value)
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(Int(seconds * 1_000)))
                guard !once.done else { return }
                once.done = true
                continuation.resume(returning: nil)
            }
        }
    }

    /// Starts recording. Without sound (EP137), the picture records with silence and a warning until the teacher
    /// allows the microphone, asked once the presentation closes.
    private func start(_ candidate: LessonMicrophone.Candidate, channels: Int, fallback: Bool, origin: LessonRecord.Origin,
                       withSound: Bool) throws {
        var settings = options.settings
        settings.channels = channels
        let dateStart = Date()
        let hostStart = CMClockGetTime(hostClock)
        let folder = try LessonFolder.make(in: options.root, start: dateStart, timeZone: options.timeZone)
        let log = LessonLog(start: dateStart, timeZone: options.timeZone, origin: origin,
                            microphone: .init(name: candidate.name, preferred: !fallback, sampleRate: settings.sampleRate,
                                              channels: settings.channels),
                            video: .init(codec: "h264", width: settings.width, height: settings.height, maxFrameRate: options.maxFrameRate),
                            audio: .init(codec: "aac", sampleRate: settings.sampleRate, channels: settings.channels,
                                         bitRate: settings.audioBitRate))
        let recording = Recording(folder: folder, hostStart: hostStart, dateStart: dateStart, candidate: candidate,
                                  channels: settings.channels, settings: settings, log: log,
                                  health: LessonAudioHealth(start: 0, warnAfter: options.warnAfter, startupLimit: options.startupLimit),
                                  completionDelay: options.frameCompletionDelay)
        do {
            // The record first, so even a lesson that stops while its encoder starts says what it is.
            try recording.log.record.write(to: folder)
            try startSegment(recording, at: hostStart)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        self.recording = recording
        self.folder = folder
        recording.document = .some(presenting == .off ? nil : scene?.document)
        recording.log.show(presenting == .off ? nil : scene?.document, at: dateStart)
        if withSound { startSource(recording) } else { recording.noAccess = LessonMicrophoneAccess.askingWarning }
        holdPower(recording)
        if options.ticksByTimer {
            recording.frameTimer = repeating(1 / Double(max(1, options.maxFrameRate))) { [weak self] in self?.frame() }
        }
        recording.healthTimer = repeating(Self.checkInterval) { [weak self] in self?.check() }
        setStatus(PresentLessonStatus(state: .recording, startedAt: dateStart, micName: candidate.name, micIsFallback: fallback,
                                      warning: recording.noAccess))
        // EP213: the camera is found and opened in the background, after the lesson is already recording.
        startCamera(recording)
        // Not inside start(): preparing the papers (decoding, the GPU's first take) can take a second, and start() would
        // hold the main thread, and the projector, for it. The first frame follows its preparation (`frame` prepares).
        Task { @MainActor [weak self, weak recording] in
            guard let self, let recording, recording === self.recording else { return }
            self.frame()
            self.checkpoint(recording)
        }
        lessonLog.info("Lesson started in \(folder.lastPathComponent, privacy: .public) from the \(origin.rawValue, privacy: .public): \(candidate.name, privacy: .public), \(settings.channels) ch \(Int(settings.sampleRate)) Hz, AAC \(settings.audioBitRate) bit/s")
    }

    private func repeating(_ interval: TimeInterval, _ body: @escaping @MainActor () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in MainActor.assumeIsolated { body() } }
        // Common modes: the recording keeps its frames while the menu-bar window is open or a menu tracks.
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    /// Starts the next video file at `time`. A file that cannot start leaves nothing behind.
    private func startSegment(_ recording: Recording, at time: CMTime) throws {
        let number = recording.segment + 1
        let name = LessonFolder.videoName(segment: number)
        let url = recording.folder.appendingPathComponent(name)
        let existed = FileManager.default.fileExists(atPath: url.path)
        fileAttempts += 1
        let writer: LessonSegmentWriter
        do {
            writer = try LessonSegmentWriter(url: url, settings: recording.settings)
            try writer.start(at: time)
        } catch {
            if !existed { try? FileManager.default.removeItem(at: url) }
            lessonLog.error("\(name, privacy: .public) could not start: \(error.localizedDescription, privacy: .public)")
            throw error
        }
        recording.segment = number
        recording.writer = writer
        recording.flight = FramesInFlight()
        recording.sink.use(writer)
        recording.log.startFile(name, at: date(time, in: recording))
        recording.segmentStart = time
        recording.segmentGrewAt = time
        recording.segmentBytes = 0
        recording.segmentProven = false
        recording.lastFrameTime = nil
        recording.lastStamp = nil
        recording.dirty = true
        lessonLog.info("\(name, privacy: .public) started, AAC \(recording.settings.audioBitRate) bit/s")
    }

    /// Starts the next video file after a sleep or a failed file. When it cannot start, the Mac and the iPad say the
    /// video is not being saved, `lesson.json` records it, and the next try waits longer (`retryDelay`).
    @discardableResult
    private func resumeSegment(_ recording: Recording, at time: CMTime) -> Bool {
        do {
            try startSegment(recording, at: time)
            return true
        } catch {
            notRecording(recording, from: time, at: time)
            recording.failures += 1
            recording.retryAt = time + CMTime(seconds: Self.retryDelay(after: recording.failures), preferredTimescale: 1_000)
            return false
        }
    }

    /// Opens a "not recording" warning from `from`, unless one is open.
    private func notRecording(_ recording: Recording, from: CMTime, at now: CMTime) {
        guard recording.writeFailures.last.map({ $0.to != nil }) ?? true else { return }
        recording.writeFailures.append(.init(problem: .notRecording, from: max(0, seconds(from, in: recording)),
                                             warnedAt: seconds(now, in: recording)))
        checkpoint(recording)
    }

    /// Why the current file is not keeping the lesson, if it is not: the writer failed (the encoder refused its
    /// settings, the disk is full), nothing new reached the disk for `dataLimit`, or the picture or the sound has not
    /// been taken for `mediaLimit`. A check that comes late (the main thread was held up) only looks for a failure.
    private func segmentProblem(_ recording: Recording, writer: LessonSegmentWriter, at now: CMTime, steady: Bool) -> String? {
        if let failure = writer.failure { return failure }
        let bytes = writer.bytesOnDisk
        if bytes > recording.segmentBytes {
            recording.segmentBytes = bytes
            recording.segmentGrewAt = now
        }
        guard steady else {
            recording.segmentGrewAt = max(recording.segmentGrewAt, now)
            return nil
        }
        if (now - recording.segmentGrewAt).seconds > dataLimit {
            return bytes == 0 ? "nothing reached the disk in \(Int(dataLimit)) s" : "the file stopped growing for \(Int(dataLimit)) s"
        }
        let written = writer.written
        if (now - (written.video ?? recording.segmentStart)).seconds > Self.mediaLimit {
            return "no picture taken for \(Int(Self.mediaLimit)) s"
        }
        if (now - (written.audio ?? recording.segmentStart)).seconds > Self.mediaLimit {
            return "no sound taken for \(Int(Self.mediaLimit)) s"
        }
        return nil
    }

    /// The current file has saved media: any "not recording" warning ends where it started.
    private func verify(_ recording: Recording, writer: LessonSegmentWriter) {
        guard !recording.segmentProven, recording.segmentBytes > 0, writer.holdsPlayableMedia else { return }
        recording.segmentProven = true
        recording.anyProven = true
        recording.failures = 0
        recording.retryAt = nil
        if let last = recording.writeFailures.indices.last, recording.writeFailures[last].to == nil {
            recording.writeFailures[last].to = max(recording.writeFailures[last].from, seconds(recording.segmentStart, in: recording))
            checkpoint(recording)
        }
        lessonLog.info("\(LessonFolder.videoName(segment: recording.segment), privacy: .public) is saving")
    }

    /// The current file stopped keeping the lesson. It is closed with what it holds; a failed writer's file that holds
    /// nothing playable is deleted and taken off the list, and its name used again. The warning shows at once, and the
    /// next file is tried after `retryDelay` (at once when this one had saved media).
    private func failSegment(_ recording: Recording, writer: LessonSegmentWriter, at now: CMTime, because problem: String) {
        let name = writer.url.lastPathComponent
        let dead = writer.failure != nil
        let bytes = max(recording.segmentBytes, writer.bytesOnDisk)
        // The file saved nothing when it has no bytes, or, from a failed writer, which writes nothing more, bytes no
        // player can play: with the microphone sending nothing at first, the picture can reach the disk before the
        // encoder refuses the first sound, the silence filled in (EP150).
        let savedNothing = bytes == 0 || (dead && !writer.holdsPlayableMedia)
        lessonLog.error("\(name, privacy: .public) stopped saving after \(bytes) bytes: \(problem, privacy: .public)")
        recording.writer = nil
        recording.sink.use(nil)
        if savedNothing, dead {
            // Nothing in it plays and nothing more comes, so the file goes now.
            try? FileManager.default.removeItem(at: writer.url)
            recording.log.dropFile(name)
            recording.segment -= 1
        } else {
            recording.log.endFile(at: date(savedNothing ? now : recording.segmentGrewAt, in: recording))
        }
        // A failed writer lands no frame (appendVideo refuses), so only a live one is waited for.
        let flight = dead ? nil : recording.flight
        let limit = options.frameDrainLimit
        Task {
            await flight?.drained(within: limit)
            _ = await writer.finish()
        }
        notRecording(recording, from: savedNothing ? recording.segmentStart : recording.segmentGrewAt, at: now)
        // The encoder failed on a file that saved nothing before any file of the lesson saved media: try the next with
        // a rate it always takes.
        if !recording.anyProven, dead, savedNothing, let safe = options.safeAudioBitRate, recording.settings.audioBitRate != safe {
            lessonLog.notice("Trying AAC \(safe) bit/s instead of \(recording.settings.audioBitRate)")
            recording.settings.fixedAudioBitRate = safe
            recording.log.useAudioBitRate(safe)
        }
        let delay: TimeInterval
        if recording.segmentProven {
            recording.failures = 1
            delay = 0
        } else {
            recording.failures += 1
            delay = Self.retryDelay(after: recording.failures)
        }
        recording.retryAt = now + CMTime(seconds: delay, preferredTimescale: 1_000)
        checkpoint(recording)
    }

    private func startSource(_ recording: Recording) {
        guard recording.noAccess == nil else { return }
        recording.source?.stop()
        recording.source = nil
        recording.sourceDisconnected = false
        do {
            let source = try microphones.makeSource(recording.candidate)
            let sink = recording.sink
            sink.microphoneStarts()
            try source.start(settings: recording.settings, onSample: { sink.take($0) }, onEvent: { [weak self] event in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.audioEvent(event) } }
            })
            recording.source = source
        } catch {
            sourceGone(recording)
        }
    }

    private func sourceGone(_ recording: Recording) {
        recording.source?.stop()
        recording.source = nil
        recording.sourceDisconnected = true
        recording.health.disconnected(at: seconds(CMClockGetTime(hostClock), in: recording))
    }

    private func audioEvent(_ event: LessonAudioEvent) {
        guard let recording else { return }
        switch event {
        case .disconnected: sourceGone(recording)
        }
    }

    /// The teacher answered macOS's dialog, shown once the presentation closed, for a lesson recording without sound.
    private func accessAnswered(_ on: Bool) {
        guard let recording, recording.noAccess != nil else { return }
        recording.noAccess = on ? nil : LessonMicrophoneAccess.offWarning
        if on, !recording.sleeping { startSource(recording) }
        check()
    }

    /// A microphone was plugged in or out: when the lesson's microphone is back, record from it again. The list is
    /// asked for off the main thread.
    private func microphonesChanged() {
        if presenting != .off, recording == nil, !starting { Task { await refreshReadiness() } }
        guard let recording, recording.sourceDisconnected, !recording.sleeping else { return }
        let microphones = self.microphones
        Task {
            guard let candidates = await answer(within: options.microphoneTimeout, { await microphones.candidates() }),
                  recording === self.recording, recording.sourceDisconnected, !recording.sleeping else { return }
            let back = candidates.contains { $0.id == recording.candidate.id }
                || candidates.contains { $0.name == recording.candidate.name }
            if back { startSource(recording) }
        }
    }

    // MARK: Camera (EP213)

    /// Looks for a camera and records it beside the presentation. Returns at once: the search, macOS's permission and
    /// opening the device are all off the lesson's start, and a lesson with no camera records exactly as before.
    private func startCamera(_ recording: Recording) {
        guard recording.camera == nil, !recording.cameraStarting, !recording.sleeping else { return }
        let cameras = self.cameras
        guard cameras.access == .allowed else {
            lessonLog.notice("Camera: access is \(cameras.access.rawValue, privacy: .public); the lesson records without it")
            return sayNoCamera(recording)
        }
        recording.cameraStarting = true
        recording.cameraSearches += 1
        let timeout = options.cameraTimeout
        Task {
            let found = await answer(within: timeout) {
                let found = await cameras.candidates()
                recording.cameraSearches -= 1
                return found
            }
            recording.cameraStarting = false
            guard recording === self.recording, !recording.sleeping, recording.camera == nil else { return }
            guard let found else {
                lessonLog.notice("Camera: not listed within \(self.options.cameraTimeout) s; the lesson records without it")
                return self.sayNoCamera(recording)
            }
            guard let candidate = LessonCamera.choose(from: found) else {
                lessonLog.notice("Camera: none connected; the lesson records without it")
                return self.sayNoCamera(recording)
            }
            self.openCamera(candidate, in: recording)
        }
    }

    private func openCamera(_ candidate: LessonCamera.Candidate, in recording: Recording) {
        let name = LessonFolder.cameraName(segment: recording.cameraSegment + 1)
        do {
            let writer = try LessonCameraWriter(url: recording.folder.appendingPathComponent(name), settings: options.camera)
            let source = try cameras.makeSource(candidate)
            let track = CameraTrack(candidate: candidate, source: source, writer: writer, name: name,
                                    openedAt: CMClockGetTime(hostClock))
            recording.camera = track
            try source.start(settings: options.camera, onFrame: { [weak self] sample in
                guard writer.append(sample) == .first else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.cameraStarted(track) } }
            }, onEvent: { [weak self] event in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.cameraEvent(event, track: track) } }
            })
            lessonLog.info("Camera \(candidate.name, privacy: .public) opening for \(name, privacy: .public)")
        } catch {
            lessonLog.error("Camera \(candidate.name, privacy: .public) could not start: \(error.localizedDescription, privacy: .public)")
            if let track = recording.camera, track.candidate == candidate { _ = closeCamera(recording, because: "it could not start") }
            sayNoCamera(recording)
        }
    }

    /// EP230: the Mac's menu and the iPad say "No camera". It only changes words: nothing here touches the recording or
    /// the retries. It is said the moment it is known, with no wait of its own: a camera still being found or opened at
    /// the start says nothing, however long it takes (2.7 s with a real iPhone), until it records, goes away, is not
    /// listed within `cameraTimeout`, or sends nothing for `cameraStartupLimit` and is closed.
    private func sayNoCamera(_ recording: Recording) {
        guard recording === self.recording, !recording.sleeping, !recording.cameraMissing else { return }
        recording.cameraMissing = true
        setStatus(status)
    }

    /// The camera's first frame landed: its file is listed in `lesson.json` from that frame, and the Mac and the iPad
    /// say the camera records.
    private func cameraStarted(_ track: CameraTrack) {
        guard let recording, recording.camera === track else { return }
        logCameraStart(track, in: recording)
        recording.cameraMissing = false
        setStatus(status)
    }

    private func logCameraStart(_ track: CameraTrack, in recording: Recording) {
        guard !track.logged, let first = track.writer.firstFrame else { return }
        track.logged = true
        recording.cameraSegment += 1
        let settings = options.camera
        recording.log.startCameraFile(track.name, at: date(first, in: recording), camera: .init(
            name: track.candidate.name, centerStage: track.source.centerStage, codec: "h264", width: settings.width,
            height: settings.height, frameRate: settings.frameRate))
        checkpoint(recording)
        lessonLog.info("\(track.name, privacy: .public) is saving \(track.candidate.name, privacy: .public) from \(self.seconds(first, in: recording), format: .fixed(precision: 3)) s, Center Stage \(track.source.centerStage ? "on" : "off", privacy: .public)")
    }

    private func cameraEvent(_ event: LessonVideoEvent, track: CameraTrack) {
        guard let recording, recording.camera === track else { return }
        switch event {
        case .disconnected: _ = closeCamera(recording, because: "it was disconnected")
        }
    }

    /// Stops the camera and ends its file at its last frame, so nothing (no black picture) follows the camera stopping;
    /// the lesson's own file goes on. Returns the file's finishing, which End lesson waits for.
    @discardableResult
    private func closeCamera(_ recording: Recording, because reason: String) -> Task<Void, Never>? {
        guard let track = recording.camera else { return nil }
        recording.camera = nil
        track.source.stop()
        let saved = track.writer.close()
        if let saved {
            // A first frame that landed while this ran is listed now.
            logCameraStart(track, in: recording)
            recording.log.endCameraFile(at: date(saved.end, in: recording))
            checkpoint(recording)
        }
        lessonLog.notice("Camera \(track.candidate.name, privacy: .public) stopped (\(reason, privacy: .public)) after \(track.writer.frameCount) frames; the lesson goes on")
        let writer = track.writer
        let finishing = Task.detached {
            if await !writer.finish(), writer.frameCount > 0 {
                lessonLog.error("\(writer.url.lastPathComponent, privacy: .public) did not finish cleanly: \(writer.failure ?? "unknown", privacy: .public); it plays up to its last fragment")
            }
        }
        recording.cameraFinishing.append(finishing)
        // Closed for the Mac's sleep, it is opened again on waking: not missing unless that fails.
        if !recording.sleeping { recording.cameraMissing = true }
        if recording === self.recording { setStatus(status) }
        return finishing
    }

    /// Once a second, from `check`: a camera whose writer failed, that never sent a frame, or that stopped sending
    /// (its cable pulled without macOS saying so) is closed at its last frame. With no camera, it is retried (EP214).
    private func checkCamera(_ recording: Recording, at now: CMTime) {
        guard let track = recording.camera else { return retryCamera(recording, at: now) }
        recording.cameraIdleSince = nil
        if let failure = track.writer.failure {
            closeCamera(recording, because: "its file failed: \(failure)")
        } else if let last = track.writer.lastFrame {
            if (now - last).seconds > options.cameraStallLimit {
                closeCamera(recording, because: "no frame for \(Int(options.cameraStallLimit)) s")
            }
        } else if (now - track.openedAt).seconds > options.cameraStartupLimit {
            closeCamera(recording, because: "no frame in \(Int(options.cameraStartupLimit)) s")
        }
    }

    /// EP214: once a second, from `checkCamera`, while the lesson has no camera: after `cameraRetryInterval` with none,
    /// the camera is looked for again, as when it is plugged back in, so a camera that froze without macOS saying so
    /// (a wireless phone, still listed) comes back in the next file, `camera-2.mp4`. A retry is a search off the main
    /// thread and nothing more: it shows no warning, writes nothing until the camera sends a frame, and stops with the
    /// lesson (the check stops at End lesson and while the Mac sleeps). Never while the camera is not allowed, and never
    /// on top of a search macOS has not answered.
    private func retryCamera(_ recording: Recording, at now: CMTime) {
        guard !recording.cameraStarting, cameras.access == .allowed else {
            recording.cameraIdleSince = nil
            return
        }
        guard let since = recording.cameraIdleSince else {
            recording.cameraIdleSince = now
            return
        }
        let idle = (now - since).seconds
        // EP230: due at the check nearest the interval. The timer's checks are a hair more or less than a second apart,
        // so asking for the whole interval left a retry to chance: 29.9999 s was too early, and it came a second late.
        guard idle >= options.cameraRetryInterval - Self.checkInterval / 2 else { return }
        recording.cameraIdleSince = now
        recording.cameraRetries += 1
        guard recording.cameraSearches == 0 else {
            return lessonLog.notice("Camera retry \(recording.cameraRetries): skipped, macOS has not answered the last camera search")
        }
        lessonLog.notice("Camera retry \(recording.cameraRetries): no camera for \(Int(idle.rounded())) s, looking again")
        startCamera(recording)
    }

    /// A camera was plugged in or out: Ready to teach hears of it, and a lesson recording without a camera picks the
    /// camera up (a new file, `camera-2.mp4`).
    private func camerasChanged() {
        if presenting != .off, recording == nil, !starting { Task { await refreshReadiness() } }
        guard let recording, recording.camera == nil, !recording.sleeping else { return }
        startCamera(recording)
    }

    // MARK: Picture

    /// A new scene from the iPad, whether or not the presentation window is shown. The picture is recorded from `replay`
    /// (EP211); this keeps `lesson.json`'s documents, at the times the class saw them.
    func present(_ scene: PresentScene, status: PresentHost.Status) {
        self.scene = scene
        if (presenting == .off) != (status == .off) { watchReadiness(status != .off) }
        presenting = status
        guard let recording else { return }
        let document = status == .off ? nil : Self.shownDocument(scene)
        if recording.document != .some(document) {
            recording.document = .some(document)
            recording.log.show(document, at: Date())
            checkpoint(recording)
        }
    }

    /// When `scene`, the one about to be recorded, shows papers the canvas has not drawn yet, draws them now and untimed by
    /// `frame()`: turning a page into a bitmap and the GPU's first take of it take far longer than a frame, and are not
    /// to land in one.
    private func prepare(_ recording: Recording, scene: PresentScene?) {
        guard let renderer = recording.renderer else { return }
        // The first buffer from the writer's pool and the first copy out of the renderer are one-time costs as well.
        if !recording.warmed, let writer = recording.writer, let buffer = writer.makePixelBuffer() {
            recording.warmed = true
            _ = renderer.drawAndWait(into: buffer)
        }
        guard let scene else { return }
        let papers = scene.frame?.pages.map(\.asset) ?? []
        guard papers != recording.preparedPapers else { return }
        recording.preparedPapers = papers
        recording.paperChanged = true
        recording.canvas.layOutLatest(scene, status: .off)
        renderer.prepare()
    }

    /// The document the class sees, for `lesson.json`: the one the iPad named, or, while the teacher has swapped the
    /// class onto that worksheet's Teacher copy (EP130), its Teacher copy, listed under the worksheet's id with the
    /// role `teacher`. Its pages are recorded, as the class saw them (`LessonPicture`, EP181).
    static func shownDocument(_ scene: PresentScene) -> PresentLessonDocument? {
        guard var document = scene.document else { return nil }
        if scene.presented?.showsTeacherCopy == true, document.role == .student { document.role = .teacher }
        return document
    }

    /// The scene the recording shows for `replayed`; nil is the neutral card.
    private func recordedScene(_ recording: Recording, _ replayed: PresentReplay.Shown) -> (scene: PresentScene?, changed: Bool) {
        let current = replayed.status == .off ? nil : replayed.scene
        let choice = LessonPicture.choice(for: current)
        let shown = recording.picture.next(current)
        // A held frame or the card does not change while it is held.
        let changed = choice == .live || choice != recording.lastChoice
        recording.lastChoice = choice
        return (shown, changed)
    }

    /// Every `maxFrameRate` tick: a frame when the picture changed or is still moving (scrolling plays back smoothly, as
    /// on the projector, EP141), else the last frame again once every `keepAlive`. Each frame is drawn as the picture was
    /// at the time it is saved at, so the sound stays with what the class saw: `PresentReplay.delay` ago, as the iPad
    /// captured it (EP211), so ink the Wi-Fi held back lands as it was written, not all at once. A file's first frame
    /// is drawn for its start, and the next once the playhead has passed it.
    private func frame() {
        frame(at: CMClockGetTime(hostClock))
    }

    /// Test seam (with `Options.ticksByTimer` false): one tick of the frame timer as if it fired at host time `now`,
    /// returning once its frame has left the GPU, so the next tick starts afresh.
    func tick(at now: CMTime) async {
        frame(at: now)
        guard let flight = recording?.flight else { return }
        await flight.drained(within: options.frameDrainLimit)
    }

    private func frame(at now: CMTime) {
        guard let recording, !recording.sleeping, let writer = recording.writer else { return }
        let stamp = max(now - Self.replayDelay, recording.segmentStart)
        if let last = recording.lastStamp, stamp <= last { return }
        let replayed = replay.shown(at: stamp.seconds)
        prepare(recording, scene: replayed.status == .off ? nil : replayed.scene)
        let began = CACurrentMediaTime()
        var parts = FrameParts()
        parts.first = framesTimed == 0
        parts.afterPaper = recording.paperChanged
        recording.paperChanged = false
        framesTimed += 1
        defer {
            let work = CACurrentMediaTime() - began
            if work > longestFrameWork {
                longestFrameWork = work
                longestFrameBreakdown = parts.text(total: work)
            }
        }
        var buffer = recording.lastFrame
        // No frame has landed yet but one is on the GPU: the same picture is not drawn again until it does.
        let awaiting = buffer == nil && recording.flight.pending > 0
        if recording.dirty || recording.moving || replayed.mark != recording.lastMark || (buffer == nil && !awaiting) {
            recording.dirty = false
            recording.moving = false
            recording.lastMark = replayed.mark
            let (shown, changed) = recordedScene(recording, replayed)
            if changed || (buffer == nil && !awaiting) {
                switch draw(shown, at: stamp, recording: recording, writer: writer, parts: &parts) {
                case .saved:
                    // On the GPU: it appends the frame itself when it is drawn (and sets `lastFrame` then), and this tick does not wait for it.
                    recording.lastStamp = stamp
                    recording.moving = recording.canvas.isRefreshing
                    return
                case .drawn(let fresh):
                    buffer = fresh
                    recording.moving = recording.canvas.isRefreshing
                case .busy:
                    // Every target is still on the GPU: no frame this tick, and the next draws afresh.
                    recording.dirty = true
                    recording.lastChoice = nil
                    return
                case .failed:
                    break
                }
            }
        } else if let last = recording.lastFrameTime, (stamp - last).seconds < options.keepAlive {
            return
        }
        let appendStart = CACurrentMediaTime()
        let appended = buffer.map { writer.appendVideo($0, at: stamp) } ?? false
        parts.append = CACurrentMediaTime() - appendStart
        guard let buffer, appended else { return }
        recording.lastFrame = buffer
        recording.lastFrameTime = stamp
        recording.lastStamp = stamp
    }

    /// Ending a file: draws the picture from its last frame up to `end`, the `PresentReplay.delay` the recording runs
    /// behind, so the file ends with what the class saw at the end (EP211), and once more at `end` itself, so the picture
    /// runs to the end of the sound (a video track ends with its last frame). Drawn and waited for: nothing is timed now.
    private func playOut(_ recording: Recording, writer: LessonSegmentWriter, until end: CMTime) async {
        let step = CMTime(value: 1, timescale: CMTimeScale(max(1, options.maxFrameRate)))
        var time = max(recording.lastStamp.map { $0 + step } ?? recording.segmentStart, end - Self.replayDelay)
        var parts = FrameParts()
        // The encoder takes frames in real time: one it is not ready for is waited for, up to this much in all.
        var patience: TimeInterval = Self.playOutPatience
        func save(_ shown: PresentScene?, at time: CMTime) async -> Bool {
            guard case .drawn(let buffer) = draw(shown, at: time, recording: recording, writer: writer, parts: &parts, waits: true)
            else { return false }
            recording.moving = recording.canvas.isRefreshing
            while !writer.appendVideo(buffer, at: time) {
                guard patience > 0, writer.failure == nil, writer.written.video.map({ $0 < time }) ?? true else { return false }
                try? await Task.sleep(for: .milliseconds(5))
                patience -= 0.005
            }
            recording.lastStamp = time
            return true
        }
        while time < end {
            let replayed = replay.shown(at: time.seconds)
            if recording.moving || replayed.mark != recording.lastMark || recording.lastStamp == nil {
                prepare(recording, scene: replayed.status == .off ? nil : replayed.scene)
                let (shown, changed) = recordedScene(recording, replayed)
                recording.moving = false
                var saved = !changed && recording.lastStamp != nil
                if !saved { saved = await save(shown, at: time) }
                // A picture that did not reach the file is drawn again at the next step.
                if saved {
                    recording.lastMark = replayed.mark
                } else {
                    recording.lastMark = nil
                    recording.lastChoice = nil
                }
            }
            time = time + step
        }
        let replayed = replay.shown(at: end.seconds)
        prepare(recording, scene: replayed.status == .off ? nil : replayed.scene)
        _ = await save(recordedScene(recording, replayed).scene, at: end)
    }

    /// Going to sleep: the same stretch `playOut` draws, drawn now and kept, so nothing is touched after the Mac sleeps.
    private func renderOut(_ recording: Recording, writer: LessonSegmentWriter, until end: CMTime) -> [(CVPixelBuffer, CMTime)] {
        let step = CMTime(value: 1, timescale: CMTimeScale(max(1, options.maxFrameRate)))
        var time = max(recording.lastStamp.map { $0 + step } ?? recording.segmentStart, end - Self.replayDelay)
        var parts = FrameParts()
        var frames: [(CVPixelBuffer, CMTime)] = []
        func save(_ shown: PresentScene?, at time: CMTime) -> Bool {
            guard case .drawn(let buffer) = draw(shown, at: time, recording: recording, writer: writer, parts: &parts, waits: true)
            else { return false }
            recording.moving = recording.canvas.isRefreshing
            frames.append((buffer, time))
            recording.lastStamp = time
            return true
        }
        while time < end {
            let replayed = replay.shown(at: time.seconds)
            if recording.moving || replayed.mark != recording.lastMark || recording.lastStamp == nil {
                prepare(recording, scene: replayed.status == .off ? nil : replayed.scene)
                let (shown, changed) = recordedScene(recording, replayed)
                recording.moving = false
                var saved = !changed && recording.lastStamp != nil
                if !saved { saved = save(shown, at: time) }
                if saved {
                    recording.lastMark = replayed.mark
                } else {
                    recording.lastMark = nil
                    recording.lastChoice = nil
                }
            }
            time = time + step
        }
        let replayed = replay.shown(at: end.seconds)
        prepare(recording, scene: replayed.status == .off ? nil : replayed.scene)
        _ = save(recordedScene(recording, replayed).scene, at: end)
        return frames
    }

    /// The longest End lesson waits, in all, for the encoder to take the last second's frames.
    private static let playOutPatience: TimeInterval = 2

    /// A frame the GPU drew has been appended: it is the one the keep-alive repeats, while its file is still the current one.
    private func landed(_ frame: CVPixelBuffer, at time: CMTime, writer: LessonSegmentWriter) {
        guard let recording, recording.writer === writer, recording.lastFrameTime.map({ $0 < time }) ?? true else { return }
        recording.lastFrame = frame
        recording.lastFrameTime = time
    }

    /// What one recorder frame spent its time on (seconds), for `longestFrameBreakdown`.
    private struct FrameParts {
        var canvas = 0.0, buffer = 0.0, gpu = 0.0, append = 0.0
        var first = false, afterPaper = false
        func text(total: TimeInterval) -> String {
            String(format: "total %.0f ms: canvas.render %.0f, pixel buffer %.0f, GPU submit %.0f, appendVideo %.0f; first frame %@, after paper change %@",
                   total * 1_000, canvas * 1_000, buffer * 1_000, gpu * 1_000, append * 1_000, first ? "yes" : "no", afterPaper ? "yes" : "no")
        }
    }

    private enum Drawn {
        /// Handed to the GPU, which appends it at the time given when it is drawn.
        case saved
        /// Drawn on the CPU, to be appended.
        case drawn(CVPixelBuffer)
        case busy
        case failed
    }

    /// Draws `scene` for `time`. A timed frame (`waits` false) is handed to the GPU, which appends it itself; with
    /// `waits`, the GPU's frame is waited for and returned, to be appended.
    private func draw(_ scene: PresentScene?, at time: CMTime, recording: Recording, writer: LessonSegmentWriter,
                      parts: inout FrameParts, waits: Bool = false) -> Drawn {
        // The host clock is the one the link stamps arrivals by (`CACurrentMediaTime`).
        var mark = CACurrentMediaTime()
        func lap() -> TimeInterval { defer { mark = CACurrentMediaTime() }; return mark.distance(to: CACurrentMediaTime()) }
        recording.canvas.render(scene ?? PresentScene(), status: .off, at: time.seconds)
        parts.canvas = lap()
        let made = writer.makePixelBuffer()
        parts.buffer = lap()
        guard let buffer = made else { return .failed }
        if waits, let renderer = recording.renderer, renderer.drawAndWait(into: buffer) { return .drawn(buffer) }
        if !waits, let renderer = recording.renderer {
            // The completion belongs to this writer alone: a writer that has finished, or been replaced, drops the frame.
            nonisolated(unsafe) let frame = buffer
            let flight = recording.flight
            flight.enter()
            let submitted = renderer.submit(into: buffer) { [weak self, writer] ok in
                let landed = ok && writer.appendVideo(frame, at: time)
                flight.leave()
                // Only a frame that has landed may be kept alive: the buffer is no longer being written.
                if landed { DispatchQueue.main.async { MainActor.assumeIsolated { self?.landed(frame, at: time, writer: writer) } } }
            }
            if submitted != .drawing { flight.leave() }
            parts.gpu = lap()
            switch submitted {
            case .drawing: return .saved
            case .busy: return .busy
            case .failed: break
            }
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: CVPixelBufferGetWidth(buffer),
                                      height: CVPixelBufferGetHeight(buffer), bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return .failed }
        context.setFillColor(NSColor.black.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        recording.canvas.draw(into: context, scale: CGFloat(context.width) / recording.canvas.bounds.width)
        return .drawn(buffer)
    }

    // MARK: Health and checkpoints

    /// Once a second: the microphone's health, silence for a microphone that sends nothing, a file that is not saving
    /// (EP134), and `lesson.json` every few seconds.
    private func check() {
        guard let recording, !recording.sleeping else { return }
        let now = CMClockGetTime(hostClock)
        let steady = recording.lastCheck.map { (now - $0).seconds < 2.5 } ?? true
        recording.lastCheck = now
        if let heard = recording.sink.drain() {
            if let sound = heard.sound { recording.health.heard(peak: heard.peak, at: seconds(sound, in: recording)) }
            if heard.sound != heard.buffer { recording.health.heard(peak: 0, at: seconds(heard.buffer, in: recording)) }
        }
        let changed = recording.health.tick(at: seconds(now, in: recording))
        checkCamera(recording, at: now)
        // While the microphone sends nothing, the audio track is kept level with the picture in silence.
        let latest = recording.sink.latest ?? recording.hostStart
        if (now - latest).seconds > 1 { recording.writer?.fillSilence(until: now - CMTime(value: 1, timescale: 4)) }
        if let writer = recording.writer {
            if let problem = segmentProblem(recording, writer: writer, at: now, steady: steady) {
                failSegment(recording, writer: writer, at: now, because: problem)
            } else {
                verify(recording, writer: writer)
            }
        } else if now >= recording.retryAt ?? now {
            resumeSegment(recording, at: now)
        }
        let failure = recording.writeFailures.last.flatMap { $0.to == nil ? $0 : nil }
        let text = { LessonAudioHealth.text(for: $0, at: self.seconds(now, in: recording)) }
        let warning = failure.map(text) ?? recording.noAccess ?? recording.health.warning.map(text)
        if warning != status.warning {
            var next = status
            next.warning = warning
            setStatus(next)
        }
        if changed || (now - recording.lastCheckpoint).seconds >= options.checkpointInterval { checkpoint(recording) }
    }

    /// EP229: counts the microphone's dropouts that ended since the last call, except silence a warning covers.
    private func countDropouts(_ recording: Recording) {
        let start = recording.hostStart.seconds
        for dropout in recording.sink.takeDropouts()
        where !recording.health.warned(from: dropout.from - start, to: dropout.to - start) {
            recording.log.addDropout(seconds: dropout.length)
        }
    }

    private func checkpoint(_ recording: Recording) {
        let now = CMClockGetTime(hostClock)
        recording.lastCheckpoint = now
        countDropouts(recording)
        recording.log.setWarnings(recording.episodes)
        recording.log.touch(at: date(now, in: recording))
        try? recording.log.record.write(to: recording.folder)
    }

    private func seconds(_ time: CMTime, in recording: Recording) -> TimeInterval {
        (time - recording.hostStart).seconds
    }

    private func date(_ time: CMTime, in recording: Recording) -> Date {
        recording.dateStart.addingTimeInterval(seconds(time, in: recording))
    }

    // MARK: Sleep

    /// The Mac is going to sleep (its lid closed): finish the file so it is whole, and go on in a new one on waking.
    private func willSleep() {
        guard let recording, !recording.sleeping else { return }
        let now = CMClockGetTime(hostClock)
        recording.sleeping = true
        recording.source?.stop()
        recording.source = nil
        recording.sink.use(nil)
        closeCamera(recording, because: "the Mac is going to sleep")
        recording.cameraIdleSince = nil
        recording.log.endFile(at: date(now, in: recording))
        // A warning open when the Mac slept ends then; the check starts afresh on waking.
        var episodes = recording.health.episodes
        if let last = episodes.indices.last, episodes[last].to == nil { episodes[last].to = seconds(now, in: recording) }
        recording.earlierEpisodes += episodes
        checkpoint(recording)
        if let writer = recording.writer {
            recording.writer = nil
            let flight = recording.flight
            nonisolated(unsafe) let last = renderOut(recording, writer: writer, until: now)
            Task {
                await flight.drained(within: options.frameDrainLimit)
                let deadline = ContinuousClock.now + .seconds(options.frameDrainLimit)
                for (buffer, time) in last {
                    while !writer.appendVideo(buffer, at: time), writer.failure == nil, ContinuousClock.now < deadline {
                        try? await Task.sleep(for: .milliseconds(5))
                    }
                }
                _ = await writer.finish(at: now)
            }
        }
    }

    private func didWake() {
        guard let recording, recording.sleeping else { return }
        let now = CMClockGetTime(hostClock)
        recording.sleeping = false
        recording.lastCheck = nil
        recording.health = LessonAudioHealth(start: seconds(now, in: recording), warnAfter: options.warnAfter,
                                             startupLimit: options.startupLimit)
        resumeSegment(recording, at: now)
        startSource(recording)
        startCamera(recording)
        checkpoint(recording)
    }

    static let powerAssertionName = "Ember Companion lesson recording"

    private func holdPower(_ recording: Recording) {
        var id = IOPMAssertionID(0)
        if IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                       Self.powerAssertionName as CFString, &id) == kIOReturnSuccess {
            recording.powerAssertion = id
        }
    }

    // MARK: Ending

    /// Ends the lesson: the file is finished, video files with nothing in them are deleted (again `lateEmptyFileSweep`
    /// later) and taken off the list, and
    /// `lesson.json` is closed, as "complete" when a playable video was saved and "failed" when none was. A failed
    /// lesson also says so on the Mac and the iPad. Waits until all is on disk; nothing here holds the main thread.
    func finish() async {
        guard let recording else { return }
        self.recording = nil
        access.lessonEnded()
        let now = CMClockGetTime(hostClock)
        recording.frameTimer?.invalidate()
        recording.healthTimer?.invalidate()
        recording.source?.stop()
        recording.source = nil
        recording.sink.use(nil)
        countDropouts(recording)
        closeCamera(recording, because: "End lesson")
        if let id = recording.powerAssertion { IOPMAssertionRelease(id) }
        folder = nil
        lastLesson = recording.folder
        setStatus(.idle)
        if let writer = recording.writer {
            recording.writer = nil
            await recording.flight.drained(within: options.frameDrainLimit)
            // The picture runs `PresentReplay.delay` behind: its last stretch is drawn now, so no video is lost (EP211).
            await playOut(recording, writer: writer, until: now)
            if await !writer.finish(at: now) {
                lessonLog.error("\(writer.url.lastPathComponent, privacy: .public) did not finish: \(writer.failure ?? "unknown", privacy: .public)")
            }
        }
        for finishing in recording.cameraFinishing { await finishing.value }
        let end = date(now, in: recording)
        recording.log.endFile(at: end)
        // Every video file with nothing in it goes, listed or not, and the list keeps only files on disk.
        Self.removeEmptyVideos(in: recording.folder)
        for file in recording.log.record.files
        where !FileManager.default.fileExists(atPath: recording.folder.appendingPathComponent(file.name).path) {
            recording.log.dropFile(file.name)
        }
        for file in recording.log.record.camera?.files ?? []
        where !FileManager.default.fileExists(atPath: recording.folder.appendingPathComponent(file.name).path) {
            recording.log.dropCameraFile(file.name)
        }
        // A writer can create its file a moment after it starts (seen on CI's virtual Macs), so a file opened just
        // before End may land empty after the sweep above: the folder is swept once more a little later.
        let folder = recording.folder
        Task.detached {
            try? await Task.sleep(for: .seconds(Self.lateEmptyFileSweep))
            Self.removeEmptyVideos(in: folder)
        }
        let saved = await Self.playable(recording.log.record.files.map { recording.folder.appendingPathComponent($0.name) })
        recording.log.setWarnings(recording.episodes)
        recording.log.finish(at: end, saved: saved)
        try? recording.log.record.write(to: recording.folder)
        if saved {
            lessonLog.info("Lesson \(recording.folder.lastPathComponent, privacy: .public) complete: \(recording.log.record.files.count) file(s)")
        } else {
            lessonLog.error("Lesson \(recording.folder.lastPathComponent, privacy: .public) failed: no playable video was saved")
            // Unless a new lesson has started meanwhile, the Mac and the iPad say this one was not recorded.
            if self.recording == nil, !starting {
                setStatus(PresentLessonStatus(state: .failed, message:
                    "The last lesson was not recorded: no video could be saved. Its folder on the Mac says what went wrong."))
            }
        }
    }

    /// How long after End the lesson's folder is swept again for empty video files.
    nonisolated static let lateEmptyFileSweep: TimeInterval = 2

    /// Deletes the lesson's video files (`lesson.mp4`, `lesson-N.mp4`, and the camera's `camera.mp4`, `camera-N.mp4`)
    /// in `folder` that hold no bytes.
    nonisolated static func removeEmptyVideos(in folder: URL) {
        let files = FileManager.default
        for name in (try? files.contentsOfDirectory(atPath: folder.path)) ?? []
        where (name.hasPrefix("lesson") || name.hasPrefix("camera")) && name.hasSuffix(".mp4") {
            let url = folder.appendingPathComponent(name)
            guard (try? files.attributesOfItem(atPath: url.path)[.size] as? Int) == 0 else { continue }
            try? files.removeItem(at: url)
            lessonLog.notice("\(name, privacy: .public) was empty and is deleted")
        }
    }

    /// At least one of `files` plays: it has a video track with some length.
    nonisolated static func playable(_ files: [URL]) async -> Bool {
        for url in files {
            let asset = AVURLAsset(url: url)
            guard let video = try? await asset.loadTracks(withMediaType: .video).first,
                  let range = try? await video.load(.timeRange), range.duration.seconds > 0 else { continue }
            return true
        }
        return false
    }

    // MARK: Menu text

    func showRecordings() {
        let target = lastLesson ?? options.root
        try? FileManager.default.createDirectory(at: options.root, withIntermediateDirectories: true)
        if lastLesson != nil { NSWorkspace.shared.activateFileViewerSelecting([target]) } else { NSWorkspace.shared.open(target) }
    }
}

/// macOS's microphone permission, through the lesson's microphones, for `LessonMicrophoneGate`.
@MainActor
private final class MicrophonePermission: LessonMicrophoneAuthorizer {
    private let microphones: LessonMicrophoneSystem

    init(_ microphones: LessonMicrophoneSystem) { self.microphones = microphones }

    var permission: LessonMicrophoneAccess.Permission { microphones.permission }
    func requestAccess() async -> Bool { await microphones.requestAccess() }
}

// MARK: - Menu

/// The menu-bar icon: the Companion's glyph, or a record symbol while a lesson records (a warning symbol while the
/// microphone is silent or gone).
struct CompanionLessonLabel: View {
    @ObservedObject var model: CompanionLessonModel

    static let idleLabel = "Ember Companion"
    static let recordingLabel = "Ember Companion, recording a lesson"

    var body: some View {
        switch model.status.state {
        case .recording:
            Image(systemName: model.status.warning == nil ? "record.circle" : "exclamationmark.triangle.fill")
                .accessibilityLabel(model.status.warning ?? Self.recordingLabel)
        default:
            Image("MenuBarGlyph").accessibilityLabel(Self.idleLabel)
        }
    }
}

/// The Companion window's Lesson recording section: Start and End lesson, the time and microphone while it records,
/// the choice when the BOYA is missing, and the recordings folder. Its warnings and failures are in the window's
/// warning row (`CompanionMenuWarning`, EP139).
struct CompanionLessonSection: View {
    @ObservedObject var model: CompanionLessonModel

    /// The camera's line while a lesson records. "No camera" comes and goes with the iPad's (EP230): both read
    /// `cameraMissing`.
    static func cameraLine(_ status: PresentLessonStatus) -> String {
        if let name = status.cameraName { return "Camera: \(name)" }
        return status.cameraMissing == true ? "No camera: recording the presentation and sound" : "Looking for the camera…"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Lesson recording").font(.headline)
            switch model.status.state {
            case .recording:
                HStack(spacing: 6) {
                    Circle().fill(Color.red).frame(width: 8, height: 8)
                    if let start = model.status.startedAt {
                        Text("Recording ") + Text(start, style: .timer)
                    } else {
                        Text("Recording")
                    }
                }
                .font(.callout.weight(.semibold))
                if let mic = model.status.micName {
                    Text(model.status.micIsFallback ? "\(mic) (not the \(LessonMicrophone.preferredName))" : mic)
                        .font(.caption).foregroundStyle(.secondary)
                }
                // EP213: the camera is optional, so no camera is said plainly, never as a warning.
                Text(Self.cameraLine(model.status))
                    .font(.caption).foregroundStyle(.secondary)
                // Its warning (not saving sound) is in the warning row at the top of the window (EP139).
                Button("End lesson") { model.end() }
            case .needsMicChoice:
                Label(model.status.message ?? "The BOYA microphone is not connected.", systemImage: "mic.slash")
                    .font(.callout).foregroundStyle(.orange)
                Text("Plug it in and start again, or record with the Mac's built-in microphone.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Record with built-in mic anyway") { model.startWithBuiltInMic() }
                    Button("Cancel") { model.end() }
                }
            case .idle, .failed:
                // Why it failed is in the warning row at the top of the window (EP139).
                Text("Records the presentation and the \(LessonMicrophone.preferredName) microphone, and the iPhone camera when it is plugged in. A Teacher copy is recorded only when you flip to it.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Start lesson") { model.start() }
            }
            Button(model.lastLesson == nil ? "Show recordings" : "Show last recording") { model.showRecordings() }
                .buttonStyle(.link)
        }
        .padding(14)
    }
}

// MARK: - Debug microphones

#if DEBUG
/// Debug-only microphones (EP129), so a lesson can be recorded on a Mac without the BOYA or a microphone prompt.
/// `-EmberLessonFakeAudio boya` offers a synthetic "BOYA BY-M1 (fake)" and a built-in microphone; `builtin` offers only
/// the built-in one, so starting asks first. The synthetic tone goes silent after `-EmberLessonFakeSilenceAfter N`
/// seconds, to see the audio-health warning. Compiled out of Release builds.
final class FakeMicrophones: LessonMicrophoneSystem {
    static let audioKey = "EmberLessonFakeAudio"
    static let silenceKey = "EmberLessonFakeSilenceAfter"
    static let boya = LessonMicrophone.Candidate(id: "fake-boya", name: "BOYA BY-M1 (fake)", isBuiltIn: false)
    static let builtIn = LessonMicrophone.Candidate(id: "fake-builtin", name: "MacBook Pro Microphone (fake)", isBuiltIn: true)

    var onChange: (() -> Void)?
    var available: [LessonMicrophone.Candidate]
    var silenceAfter: TimeInterval?
    /// macOS's answer so far. `authorized` and `authorizeDelay` set it too.
    var permission = LessonMicrophoneAccess.Permission.authorized
    /// The teacher's answer to the dialog; false is access off.
    var authorized = true {
        didSet { if permission != .notDetermined { permission = authorized ? .authorized : .denied } }
    }
    /// How long the dialog waits for the teacher; more than 0 makes the permission not yet asked.
    var authorizeDelay: TimeInterval = 0 {
        didSet { if authorizeDelay > 0 { permission = .notDetermined } }
    }
    /// Dialogs shown.
    private(set) var requests = 0
    /// The microphone's channels (the BOYA mini 2 is stereo).
    var channels = 1
    /// How long listing the microphones takes, as when Core Audio stalls.
    var answerDelay: TimeInterval = 0
    /// False: the microphone starts but never sends a buffer.
    var deliversAudio = true
    /// The tone's loudest sample; 0.2 is speech, 0.0003 (-70 dBFS) a quiet room.
    var amplitude: Float = 0.2
    /// When the microphone sends digital silence, in seconds since it started, besides `silenceAfter`.
    var silences: [Range<TimeInterval>] = []
    /// When it sends no buffers at all, in seconds since it started.
    var holes: [Range<TimeInterval>] = []
    private(set) var sources: [SyntheticAudioSource] = []

    init(available: [LessonMicrophone.Candidate], silenceAfter: TimeInterval? = nil) {
        self.available = available
        self.silenceAfter = silenceAfter
    }

    static func fromLaunchArguments() -> FakeMicrophones? {
        guard let value = UserDefaults.standard.string(forKey: audioKey)?.lowercased(), !value.isEmpty else { return nil }
        let silence = UserDefaults.standard.double(forKey: silenceKey)
        return FakeMicrophones(available: value == "builtin" ? [builtIn] : [boya, builtIn], silenceAfter: silence > 0 ? silence : nil)
    }

    func candidates() async -> [LessonMicrophone.Candidate] {
        if answerDelay > 0 { try? await Task.sleep(nanoseconds: UInt64(answerDelay * 1_000_000_000)) }
        return available
    }
    func channels(of candidate: LessonMicrophone.Candidate) async -> Int { channels }
    func requestAccess() async -> Bool {
        guard permission == .notDetermined else { return permission == .authorized }
        requests += 1
        if authorizeDelay > 0 { try? await Task.sleep(nanoseconds: UInt64(authorizeDelay * 1_000_000_000)) }
        if permission == .notDetermined { permission = authorized ? .authorized : .denied }
        return permission == .authorized
    }

    func makeSource(_ candidate: LessonMicrophone.Candidate) throws -> LessonAudioSource {
        guard available.contains(candidate) else { throw LessonAudioFailure.deviceGone(candidate.name) }
        let source = SyntheticAudioSource(name: candidate.name, silenceAfter: silenceAfter, delivers: deliversAudio, amplitude: amplitude,
                                          silences: silences, holes: holes)
        sources.append(source)
        return source
    }
}

/// A 440 Hz tone in the lesson's format (48 kHz, its channels) in 20 ms buffers on the host clock, or digital silence
/// after `silenceAfter` seconds and during `silences`; nothing at all during `holes`, or when it does not deliver.
final class SyntheticAudioSource: LessonAudioSource, @unchecked Sendable {
    let name: String
    private let silenceAfter: TimeInterval?
    private let delivers: Bool
    private let amplitude: Float
    private let silences: [Range<TimeInterval>]
    private let holes: [Range<TimeInterval>]
    private let queue = DispatchQueue(label: "EmberPadCompanion.lesson.fake-audio")
    private var timer: DispatchSourceTimer?
    private var onEvent: (@Sendable (LessonAudioEvent) -> Void)?
    private var next: CMTime?
    private var started: CMTime?
    private var phase: Double = 0
    private(set) var isRunning = false

    init(name: String, silenceAfter: TimeInterval?, delivers: Bool = true, amplitude: Float = 0.2,
         silences: [Range<TimeInterval>] = [], holes: [Range<TimeInterval>] = []) {
        self.name = name
        self.silenceAfter = silenceAfter
        self.delivers = delivers
        self.amplitude = amplitude
        self.silences = silences
        self.holes = holes
    }

    func start(settings: LessonSegmentWriter.Settings, onSample: @escaping @Sendable (CMSampleBuffer) -> Void,
               onEvent: @escaping @Sendable (LessonAudioEvent) -> Void) throws {
        self.onEvent = onEvent
        var description = AudioStreamBasicDescription(
            mSampleRate: settings.sampleRate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * settings.channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * settings.channels),
            mChannelsPerFrame: UInt32(settings.channels), mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                       magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        guard let format else { throw LessonAudioFailure.cannotCapture(name) }
        let rate = settings.sampleRate, channels = settings.channels
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            guard let self, self.delivers else { return }
            let clock = CMClockGetHostTimeClock()
            let now = CMClockGetTime(clock)
            let start = self.started ?? now
            self.started = start
            var cursor = self.next ?? now
            // Whole 20 ms buffers up to now, as a microphone delivers them.
            while (now - cursor).seconds >= 0.02 {
                let frames = Int(rate / 50)
                let at = (cursor - start).seconds
                let silent = self.silenceAfter.map { at >= $0 } ?? false || self.silences.contains { $0.contains(at) }
                var samples = [Float](repeating: 0, count: frames * channels)
                if !silent {
                    for frame in 0..<frames {
                        let value = Float(sin(self.phase)) * self.amplitude
                        self.phase += 2 * .pi * 440 / rate
                        for channel in 0..<channels { samples[frame * channels + channel] = value }
                    }
                }
                if !self.holes.contains(where: { $0.contains(at) }),
                   let sample = Self.sample(samples, frames: frames, at: cursor, format: format, rate: rate) { onSample(sample) }
                cursor = cursor + CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(rate))
            }
            self.next = cursor
        }
        self.timer = timer
        isRunning = true
        timer.resume()
    }

    private static func sample(_ samples: [Float], frames: Int, at time: CMTime, format: CMAudioFormatDescription,
                               rate: Double) -> CMSampleBuffer? {
        let bytes = samples.count * 4
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: bytes,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block else { return nil }
        let copied = samples.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                                                             offsetIntoDestination: 0, dataLength: bytes) }
        guard copied == noErr else { return nil }
        return LessonSegmentWriter.audioSample(block: block, frames: frames, at: time, format: format, sampleRate: rate)
    }

    /// The microphone was unplugged.
    func unplug() {
        stop()
        onEvent?(.disconnected)
    }

    func stop() {
        timer?.cancel()
        timer = nil
        isRunning = false
    }
}
#endif

/// EP189: the room left for recordings.
enum LessonRoom {
    /// Free space on the disk that holds `root`, or the nearest folder above it that exists; nil when macOS cannot say.
    nonisolated static func freeBytes(at root: URL) -> Int64? {
        var url = root
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 { url.deleteLastPathComponent() }
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let free = values.volumeAvailableCapacityForImportantUsage else { return nil }
        return free
    }
}
