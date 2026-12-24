import AVFoundation
import CoreMedia
import CoreVideo
import EmberSyncKit
import Foundation

// EP213: the tutor on camera. The Companion records an iPhone, wired to the Mac by USB-C and seen as a Continuity
// Camera, as `camera.mp4` beside `lesson.mp4` in the lesson's folder, on the same host clock, 1080p at 30 frames a
// second, video only: the BOYA stays the lesson's only sound, and the phone's microphone is never opened. Center Stage
// is turned off, so the picture stays as the camera frames it. The camera is optional: finding it, asking for it and opening it all happen off
// the lesson's start, and a camera that is missing, not allowed or unplugged leaves the lesson recording the
// presentation and the BOYA exactly as without one. An unplugged camera's file simply ends at its last frame.
// EP214: while a lesson records with no camera, the camera is looked for again every 30 s, so one that froze without
// macOS saying so comes back in the next file.

/// How the camera is recorded.
struct LessonCameraSettings: Equatable, Sendable {
    var width = 1_920
    var height = 1_080
    var frameRate = 30
    var bitRate = 6_000_000
    var keyFrameInterval: Double = 2
    /// As the lesson's file: a crash or an unplugged cable keeps everything up to the last fragment.
    var fragmentInterval: Double = 2

    var frameDuration: CMTime { CMTime(value: 1, timescale: CMTimeScale(max(1, frameRate))) }
}

/// A camera delivering frames for a lesson, time-stamped on the host clock (`CMClockGetHostTimeClock`), the clock the
/// lesson's picture and sound use.
protocol LessonVideoSource: AnyObject {
    var name: String { get }
    /// Center Stage is on for it.
    var centerStage: Bool { get }
    /// Returns at once: the device is opened off the main thread. One that cannot be opened reports `.disconnected`.
    /// `onFrame` and `onEvent` are called on the source's own queue.
    func start(settings: LessonCameraSettings, onFrame: @escaping @Sendable (CMSampleBuffer) -> Void,
               onEvent: @escaping @Sendable (LessonVideoEvent) -> Void) throws
    /// Returns at once; nothing is delivered after it.
    func stop()
}

enum LessonVideoEvent: Sendable {
    /// The camera was unplugged, or capture stopped by itself.
    case disconnected
}

/// The Mac's external and Continuity Cameras, and the permission to record them.
protocol LessonCameraSystem: AnyObject {
    /// Asks AVFoundation off the main thread; the caller gives up after `Options.cameraTimeout`.
    func candidates() async -> [LessonCamera.Candidate]
    /// macOS's camera permission.
    var access: PresentCameraReadiness.Access { get }
    /// Shows macOS's dialog if it was never answered; false when access is off.
    func requestAccess() async -> Bool
    /// A source for `candidate`. It touches no device until it starts.
    func makeSource(_ candidate: LessonCamera.Candidate) throws -> LessonVideoSource
    /// Called on the main thread when a camera is plugged in or out.
    var onChange: (() -> Void)? { get set }
}

enum LessonCameraFailure: Error, LocalizedError {
    case deviceGone(String)
    case cannotCapture(String)
    case cannotWrite(String)

    var errorDescription: String? {
        switch self {
        case .deviceGone(let name): "\(name) is no longer connected."
        case .cannotCapture(let name): "Could not record from \(name)."
        case .cannotWrite(let what): "The camera file could not be started (\(what))."
        }
    }
}

// MARK: - Real cameras

/// The real cameras, through AVFoundation: external cameras and Continuity Cameras only, never the Mac's own camera
/// or Desk View. The iPhone is preferred (`LessonCamera.choose`).
final class CaptureCameras: LessonCameraSystem {
    var onChange: (() -> Void)?
    private var observers: [NSObjectProtocol] = []

    init() {
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard (note.object as? AVCaptureDevice)?.hasMediaType(.video) == true else { return }
                self?.onChange?()
            })
        }
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    static let deviceTypes: [AVCaptureDevice.DeviceType] = [.continuityCamera, .external]

    func candidates() async -> [LessonCamera.Candidate] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let devices = AVCaptureDevice.DiscoverySession(deviceTypes: Self.deviceTypes, mediaType: .video,
                                                               position: .unspecified).devices
                continuation.resume(returning: devices.map { device in
                    LessonCamera.Candidate(id: device.uniqueID, name: device.localizedName,
                                           isContinuity: device.deviceType == .continuityCamera,
                                           supportsCenterStage: device.formats.contains(where: \.isCenterStageSupported))
                })
            }
        }
    }

    var access: PresentCameraReadiness.Access {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: .allowed
        case .notDetermined: .notAsked
        default: .off
        }
    }

    func requestAccess() async -> Bool {
        switch access {
        case .allowed: true
        case .off: false
        case .notAsked: await AVCaptureDevice.requestAccess(for: .video)
        }
    }

    func makeSource(_ candidate: LessonCamera.Candidate) throws -> LessonVideoSource {
        CaptureVideoSource(candidate: candidate)
    }
}

/// One camera through an `AVCaptureSession`, video only: no audio input is ever added, so the phone's microphone is
/// never opened. The session is configured, started and stopped on `sessionQueue`, never on the caller's thread, as
/// the microphone's is (EP134). Frames come scaled to the lesson's size and are re-stamped onto the host clock.
final class CaptureVideoSource: NSObject, LessonVideoSource, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    static let sessionQueue = DispatchQueue(label: "EmberPadCompanion.lesson.camera-session", qos: .userInitiated)

    let candidate: LessonCamera.Candidate
    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "EmberPadCompanion.lesson.camera", qos: .userInitiated)
    private let lock = NSLock()
    private var onFrame: (@Sendable (CMSampleBuffer) -> Void)?
    private var onEvent: (@Sendable (LessonVideoEvent) -> Void)?
    private var centerStageOn = false
    /// Touched on `sessionQueue` only.
    private var observers: [NSObjectProtocol] = []

    init(candidate: LessonCamera.Candidate) {
        self.candidate = candidate
    }

    var name: String { candidate.name }
    var centerStage: Bool { lock.withLock { centerStageOn } }

    func start(settings: LessonCameraSettings, onFrame: @escaping @Sendable (CMSampleBuffer) -> Void,
               onEvent: @escaping @Sendable (LessonVideoEvent) -> Void) {
        lock.withLock {
            self.onFrame = onFrame
            self.onEvent = onEvent
        }
        Self.sessionQueue.async { [self] in
            guard lock.withLock({ self.onFrame != nil }) else { return }
            do {
                try open(settings)
            } catch {
                lessonLog.error("Camera \(self.candidate.name, privacy: .public) could not be opened: \(error.localizedDescription, privacy: .public)")
                report(.disconnected)
            }
        }
    }

    /// On `sessionQueue`: opens the camera, sets 1080p at 30 frames a second with Center Stage turned off where it can, and starts
    /// capture.
    private func open(_ settings: LessonCameraSettings) throws {
        guard let device = AVCaptureDevice(uniqueID: candidate.id) else { throw LessonCameraFailure.deviceGone(candidate.name) }
        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        guard session.canAddInput(input), session.canAddOutput(output) else {
            session.commitConfiguration()
            throw LessonCameraFailure.cannotCapture(device.localizedName)
        }
        session.addInput(input)
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: settings.width,
            kCVPixelBufferHeightKey as String: settings.height,
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        session.addOutput(output)
        let centerStage = Self.configure(device, settings)
        session.commitConfiguration()
        lock.withLock { centerStageOn = centerStage }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: device, queue: nil) { [weak self] _ in
            self?.report(.disconnected)
        })
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] _ in
            self?.report(.disconnected)
        })
        let began = Date()
        session.startRunning()
        lessonLog.info("Camera \(device.localizedName, privacy: .public) opened in \(Date().timeIntervalSince(began), format: .fixed(precision: 1)) s, Center Stage \(centerStage ? "on" : "off", privacy: .public)")
    }

    /// The smallest format that holds the lesson's size at its frame rate, one with Center Stage first: 1080p, not 4K.
    static func format(of device: AVCaptureDevice, for settings: LessonCameraSettings) -> AVCaptureDevice.Format? {
        let rate = Double(settings.frameRate)
        func area(_ format: AVCaptureDevice.Format) -> Int {
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return Int(size.width) * Int(size.height)
        }
        return device.formats.filter { format in
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return Int(size.width) >= settings.width && Int(size.height) >= settings.height
                && format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= rate && rate <= $0.maxFrameRate }
        }.min { a, b in
            if a.isCenterStageSupported != b.isCenterStageSupported { return a.isCenterStageSupported }
            return area(a) < area(b)
        }
    }

    /// Sets the device's format and frame rate, and turns Center Stage off when the format has it. Returns whether
    /// Center Stage is on (false once it is off). A camera that refuses is recorded as it comes.
    private static func configure(_ device: AVCaptureDevice, _ settings: LessonCameraSettings) -> Bool {
        do {
            try device.lockForConfiguration()
        } catch {
            lessonLog.error("Camera \(device.localizedName, privacy: .public) could not be configured: \(error.localizedDescription, privacy: .public)")
            return false
        }
        defer { device.unlockForConfiguration() }
        if let format = format(of: device, for: settings) {
            device.activeFormat = format
            device.activeVideoMinFrameDuration = settings.frameDuration
            device.activeVideoMaxFrameDuration = settings.frameDuration
        }
        guard device.activeFormat.isCenterStageSupported else { return false }
        // The app keeps Center Stage off for the lesson: under app control, so the phone's or the Mac's own setting
        // cannot switch it back on.
        AVCaptureDevice.centerStageControlMode = .app
        AVCaptureDevice.isCenterStageEnabled = false
        return AVCaptureDevice.isCenterStageEnabled
    }

    private func report(_ event: LessonVideoEvent) {
        lock.withLock { onEvent }?(event)
    }

    func stop() {
        lock.withLock {
            onFrame = nil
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
        guard let onFrame = lock.withLock({ self.onFrame }) else { return }
        let host = CMClockGetHostTimeClock()
        guard let clock = session.synchronizationClock, !CFEqual(clock, host) else {
            onFrame(sampleBuffer)
            return
        }
        var timing = CMSampleTimingInfo(duration: CMSampleBufferGetDuration(sampleBuffer),
                                        presentationTimeStamp: CMSyncConvertTime(CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                                                                                 from: clock, to: host),
                                        decodeTimeStamp: .invalid)
        var retimed: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sampleBuffer, sampleTimingEntryCount: 1,
                                              sampleTimingArray: &timing, sampleBufferOut: &retimed)
        if let retimed { onFrame(retimed) }
    }
}

/// No camera at all: what a test run uses unless it brings its own, so a test never opens a real camera.
final class NoCameras: LessonCameraSystem {
    var onChange: (() -> Void)?
    func candidates() async -> [LessonCamera.Candidate] { [] }
    var access: PresentCameraReadiness.Access { .allowed }
    func requestAccess() async -> Bool { true }
    func makeSource(_ candidate: LessonCamera.Candidate) throws -> LessonVideoSource {
        throw LessonCameraFailure.deviceGone(candidate.name)
    }
}

// MARK: - Writer

/// Writes one camera file: H.264 video only, as a fragmented MP4, on the host clock. The file starts at its first
/// frame (`firstFrame`) and ends at its last; nothing is written for the time after the camera stopped, so an
/// unplugged camera leaves no black picture. Thread-safe: frames come on the camera's queue.
final class LessonCameraWriter: @unchecked Sendable {
    enum Appended { case first, more, dropped }

    let url: URL
    let settings: LessonCameraSettings
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let lock = NSLock()
    private var first: CMTime?
    private var last: CMTime?
    private var closed = false
    private var frames = 0

    init(url: URL, settings: LessonCameraSettings) throws {
        self.url = url
        self.settings = settings
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = false
        writer.movieFragmentInterval = CMTime(seconds: settings.fragmentInterval, preferredTimescale: 600)
        writer.movieTimeScale = 600
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: settings.width,
            AVVideoHeightKey: settings.height,
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: settings.bitRate,
                AVVideoMaxKeyFrameIntervalDurationKey: settings.keyFrameInterval,
                AVVideoExpectedSourceFrameRateKey: settings.frameRate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoAllowFrameReorderingKey: false,
            ],
        ])
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { throw LessonCameraFailure.cannotWrite("input") }
        writer.add(input)
    }

    /// Appends one frame; the first starts the file at its time.
    func append(_ sample: CMSampleBuffer) -> Appended {
        lock.withLock {
            guard !closed else { return .dropped }
            let time = CMSampleBufferGetPresentationTimeStamp(sample)
            guard time.isValid else { return .dropped }
            if first == nil {
                guard writer.startWriting() else {
                    closed = true
                    return .dropped
                }
                writer.startSession(atSourceTime: time)
                first = time
            }
            guard writer.status == .writing, last.map({ time > $0 }) ?? true, input.isReadyForMoreMediaData,
                  input.append(sample) else { return .dropped }
            last = time
            frames += 1
            return frames == 1 ? .first : .more
        }
    }

    var frameCount: Int { lock.withLock { frames } }
    var firstFrame: CMTime? { lock.withLock { frames > 0 ? first : nil } }
    var lastFrame: CMTime? { lock.withLock { last } }

    /// Takes no more frames. Returns the stretch the file holds, from its first frame to the end of its last; nil
    /// when it holds none.
    func close() -> (start: CMTime, end: CMTime)? {
        lock.withLock {
            closed = true
            guard frames > 0, let first, let last else { return nil }
            return (first, last + settings.frameDuration)
        }
    }

    /// Finishes the file after `close`. Returns false when it could not be finished cleanly; its fragments still play.
    func finish() async -> Bool {
        let ready: Bool = lock.withLock {
            closed = true
            guard frames > 0, let last, writer.status == .writing else { return false }
            writer.endSession(atSourceTime: last + settings.frameDuration)
            input.markAsFinished()
            return true
        }
        guard ready else {
            if lock.withLock({ writer.status == .writing }) { writer.cancelWriting() }
            return false
        }
        await writer.finishWriting()
        return writer.status == .completed
    }

    /// Why the file stopped taking frames, once the writer failed; nil while it writes.
    var failure: String? {
        lock.withLock {
            switch writer.status {
            case .failed: writer.error.map { "\($0.localizedDescription)" } ?? "the writer failed"
            case .cancelled: "the writer was cancelled"
            default: nil
            }
        }
    }
}

// MARK: - Debug cameras

#if DEBUG
/// Debug-only cameras (EP213), so a lesson can record a camera with no iPhone and no camera prompt.
/// `-EmberLessonFakeCamera iphone` offers a synthetic iPhone and a USB camera; `usb` only the USB camera. Compiled out
/// of Release builds.
final class FakeCameras: LessonCameraSystem {
    static let key = "EmberLessonFakeCamera"
    static let iPhone = LessonCamera.Candidate(id: "fake-iphone", name: "iPhone 16 Pro Camera (fake)", isContinuity: true,
                                               supportsCenterStage: true)
    static let usb = LessonCamera.Candidate(id: "fake-usb", name: "USB Camera (fake)", isContinuity: false,
                                            supportsCenterStage: false)

    var onChange: (() -> Void)?
    var available: [LessonCamera.Candidate]
    var access = PresentCameraReadiness.Access.allowed
    /// How long listing the cameras takes, as when macOS stalls.
    var answerDelay: TimeInterval = 0
    /// False: the camera opens but never sends a frame.
    var deliversFrames = true
    /// The camera cannot be opened at all.
    var failsToOpen = false
    /// How long the camera takes to send its first frame after opening, as a real one does.
    var firstFrameDelay: TimeInterval = 0
    private(set) var requests = 0
    /// How many times the cameras were listed.
    private(set) var searches = 0
    private(set) var sources: [SyntheticVideoSource] = []

    init(available: [LessonCamera.Candidate]) {
        self.available = available
    }

    static func fromLaunchArguments() -> FakeCameras? {
        guard let value = UserDefaults.standard.string(forKey: key)?.lowercased(), !value.isEmpty else { return nil }
        return FakeCameras(available: value == "usb" ? [usb] : [iPhone, usb])
    }

    func candidates() async -> [LessonCamera.Candidate] {
        searches += 1
        if answerDelay > 0 { try? await Task.sleep(nanoseconds: UInt64(answerDelay * 1_000_000_000)) }
        return available
    }

    func requestAccess() async -> Bool {
        if access == .notAsked {
            requests += 1
            access = .allowed
        }
        return access == .allowed
    }

    func makeSource(_ candidate: LessonCamera.Candidate) throws -> LessonVideoSource {
        guard available.contains(candidate) else { throw LessonCameraFailure.deviceGone(candidate.name) }
        let source = SyntheticVideoSource(candidate: candidate, delivers: deliversFrames, failsToOpen: failsToOpen,
                                          firstFrameDelay: firstFrameDelay)
        sources.append(source)
        return source
    }
}

/// A solid green picture at the lesson's camera size and frame rate, on the host clock; nothing when it does not
/// deliver. Synthetic only: no camera, no person.
final class SyntheticVideoSource: LessonVideoSource, @unchecked Sendable {
    let candidate: LessonCamera.Candidate
    private var delivers: Bool
    private let failsToOpen: Bool
    private let firstFrameDelay: TimeInterval
    private let queue = DispatchQueue(label: "EmberPadCompanion.lesson.fake-camera")
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var onEvent: (@Sendable (LessonVideoEvent) -> Void)?
    private(set) var isRunning = false
    private(set) var framesSent = 0

    init(candidate: LessonCamera.Candidate, delivers: Bool, failsToOpen: Bool, firstFrameDelay: TimeInterval = 0) {
        self.candidate = candidate
        self.delivers = delivers
        self.failsToOpen = failsToOpen
        self.firstFrameDelay = firstFrameDelay
    }

    var name: String { candidate.name }
    /// Center Stage is always off for a lesson.
    var centerStage: Bool { false }

    func start(settings: LessonCameraSettings, onFrame: @escaping @Sendable (CMSampleBuffer) -> Void,
               onEvent: @escaping @Sendable (LessonVideoEvent) -> Void) throws {
        lock.withLock { self.onEvent = onEvent }
        if failsToOpen {
            queue.async { [weak self] in self?.report(.disconnected) }
            return
        }
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, settings.width, settings.height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()] as CFDictionary, &made)
        guard let buffer = made else { throw LessonCameraFailure.cannotCapture(name) }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            let pixels = base.bindMemory(to: UInt32.self, capacity: CVPixelBufferGetBytesPerRow(buffer) / 4 * settings.height)
            // BGRA little-endian: green.
            for index in 0..<(CVPixelBufferGetBytesPerRow(buffer) / 4 * settings.height) { pixels[index] = 0xFF20_C040 }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        guard let format else { throw LessonCameraFailure.cannotCapture(name) }
        nonisolated(unsafe) let picture = buffer
        let duration = settings.frameDuration
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + firstFrameDelay, repeating: .nanoseconds(Int(1_000_000_000 / max(1, settings.frameRate))))
        timer.setEventHandler { [weak self] in
            guard let self, self.lock.withLock({ self.delivers }) else { return }
            var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                            decodeTimeStamp: .invalid)
            var sample: CMSampleBuffer?
            CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: picture, formatDescription: format,
                                                     sampleTiming: &timing, sampleBufferOut: &sample)
            guard let sample else { return }
            self.lock.withLock { self.framesSent += 1 }
            onFrame(sample)
        }
        lock.withLock {
            self.timer = timer
            isRunning = true
        }
        timer.resume()
    }

    private func report(_ event: LessonVideoEvent) {
        lock.withLock { onEvent }?(event)
    }

    /// EP214: the camera freezes, as a wireless phone can, without saying so: frames stop, it stays open and listed, and
    /// no event comes.
    func stall() {
        lock.withLock { delivers = false }
    }

    /// The cable was pulled: frames stop and the camera says it is gone.
    func unplug() {
        let onEvent = lock.withLock { self.onEvent }
        stop()
        onEvent?(.disconnected)
    }

    func stop() {
        lock.withLock {
            timer?.cancel()
            timer = nil
            onEvent = nil
            isRunning = false
        }
    }

    var sent: Int { lock.withLock { framesSent } }
}
#endif
