import SwiftUI
import XCTest
import EmberSyncKit
@testable import EmberPad

/// EP129: Start lesson and End lesson on the iPad, over the Present link to a Mac `PresentHost` in memory. The Mac end
/// plays the Companion's recorder: it answers each command with a lesson status. Every document here is synthetic.
@MainActor
final class PresentLessonTests: XCTestCase {
    private var controllers: [PresentController] = []

    override func tearDown() {
        for controller in controllers { controller.stop() }
        controllers = []
        super.tearDown()
    }

    private func presenting(to mac: FakeRecordingMac, student: StudentDisplayModel? = nil) async throws -> PresentController {
        let controller = PresentController(student: student ?? StudentDisplayModel())
        controllers.append(controller)
        let credential = try PairingCredential.generate()
        controller.credential = { credential }
        controller.connect = { _, _ in try await mac.connect() }
        controller.start()
        try await waitUntil { controller.light == .connected }
        return controller
    }

    func testStartAndEndLessonReachTheMacAndItsStatusComesBack() async throws {
        let mac = FakeRecordingMac(boyaConnected: true)
        let student = StudentDisplayModel()
        let record = try Self.record(role: .student)
        student.opened(record)
        let controller = try await presenting(to: mac, student: student)
        try await waitUntil { controller.lesson != nil }
        XCTAssertTrue(controller.macRecords)
        XCTAssertEqual(controller.lesson?.state, .idle)
        XCTAssertFalse(controller.isRecordingLesson)

        controller.startLesson()
        XCTAssertNotNil(controller.pendingLesson)
        try await waitUntil { controller.isRecordingLesson }
        XCTAssertNil(controller.pendingLesson, "the Mac's status names the command as handled")
        XCTAssertEqual(mac.commands.map(\.action), [.start], "the command counts once")
        XCTAssertEqual(controller.lesson?.micName, "BOYA BY-M1")
        XCTAssertEqual(mac.documents.last ?? nil, PresentLessonDocument(record), "the open document is named for lesson.json")

        controller.endLesson()
        try await waitUntil { controller.lesson?.state == .idle }
        XCTAssertEqual(mac.commands.map(\.action), [.start, .end])
    }

    func testAMissingBoyaAsksTheTeacherOnTheIPad() async throws {
        let mac = FakeRecordingMac(boyaConnected: false)
        let controller = try await presenting(to: mac)
        try await waitUntil { controller.lesson != nil }

        controller.startLesson()
        try await waitUntil { controller.asksForMicChoice }
        XCTAssertFalse(controller.isRecordingLesson)

        controller.startLessonWithBuiltInMic()
        XCTAssertFalse(controller.asksForMicChoice)
        try await waitUntil { controller.isRecordingLesson }
        XCTAssertEqual(controller.lesson?.micIsFallback, true)
        XCTAssertEqual(mac.commands.map(\.action), [.start, .startWithBuiltInMic])
        XCTAssertTrue(PresentLessonText.line(controller.lesson).contains("not the BOYA"))
    }

    func testTurningPresentOffWhileRecordingAsksFirst() async throws {
        let mac = FakeRecordingMac(boyaConnected: true)
        let controller = try await presenting(to: mac)
        try await waitUntil { controller.lesson != nil }
        controller.startLesson()
        try await waitUntil { controller.isRecordingLesson }

        controller.setOn(false)
        XCTAssertTrue(controller.isOn, "Present stays on until the teacher chooses")
        XCTAssertTrue(controller.confirmingStop)

        await controller.endLessonAndStop()
        XCTAssertFalse(controller.isOn)
        XCTAssertEqual(mac.commands.map(\.action), [.start, .end], "the lesson ended before Present stopped")
        XCTAssertNil(controller.lesson)
    }

    /// An older Companion (protocol version 4) presents as before; the iPad says to update it to record, sends no
    /// document names and no commands.
    func testAnOlderCompanionPresentsButCannotRecord() async throws {
        let mac = FakeRecordingMac(boyaConnected: true, versions: 1...4)
        let student = StudentDisplayModel()
        student.opened(try Self.record(role: .student))
        let controller = try await presenting(to: mac, student: student)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(controller.macRecords)
        XCTAssertNil(controller.lesson)
        XCTAssertNil(controller.input().document)
        controller.startLesson()
        XCTAssertNil(controller.pendingLesson)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(mac.commands.isEmpty)
        XCTAssertTrue(mac.documents.allSatisfy { $0 == nil })
    }

    func testTheOpenDocumentIsNamedWithItsRoleButATeacherCopySendsNoPage() throws {
        let student = StudentDisplayModel()
        let teacher = try Self.record(role: .teacher)
        student.opened(teacher)
        XCTAssertEqual(student.openDocument?.role, .teacher)
        XCTAssertEqual(student.openDocument?.title, "Synthetic Answers")
        let input = PresentController.input(from: student, paper: PresentPaperCache(), ink: PresentInkCache())
        XCTAssertTrue(input.pages.isEmpty && input.ink.isEmpty, "a Teacher copy still sends no page")
        student.clear()
        XCTAssertNil(student.openDocument)
    }

    func testTheBadgeTimeCountsFromTheMacsStart() {
        let start = Date(timeIntervalSince1970: 1_794_700_000)
        let status = PresentLessonStatus(state: .recording, startedAt: start, micName: "BOYA BY-M1")
        XCTAssertEqual(PresentLessonText.elapsed(status, now: start.addingTimeInterval(75)), "1:15")
        XCTAssertEqual(PresentLessonText.elapsed(status, now: start.addingTimeInterval(3_725)), "1:02:05")
        XCTAssertEqual(PresentLessonText.line(status, now: start.addingTimeInterval(5)), "Recording 0:05 · BOYA BY-M1")
    }

    // MARK: No camera (EP230)

    /// The words follow the Mac's status and nothing else: there while it says the lesson has no camera, gone when it
    /// says a camera records, and never for a Companion that says nothing about a camera or once the lesson has ended.
    func testNoCameraIsSaidOnlyWhileTheMacSaysSo() async throws {
        let mac = FakeRecordingMac(boyaConnected: true)
        let controller = try await presenting(to: mac)
        try await waitUntil { controller.lesson != nil }
        XCTAssertFalse(PresentLessonText.saysNoCamera(nil))

        controller.startLesson()
        try await waitUntil { controller.isRecordingLesson }
        XCTAssertNil(controller.lesson?.cameraMissing, "as from an older Companion")
        XCTAssertFalse(PresentLessonText.saysNoCamera(controller.lesson), "nothing said, nothing shown")

        for (missing, name) in [(false, nil), (true, nil), (false, "iPhone Camera"), (true, nil), (nil, nil)] as [(Bool?, String?)] {
            let status = PresentLessonStatus(state: .recording, startedAt: controller.lesson?.startedAt, micName: "BOYA BY-M1",
                                             cameraName: name, cameraMissing: missing)
            mac.host.setLessonStatus(status)
            try await waitUntil { controller.lesson == status }
            XCTAssertEqual(PresentLessonText.saysNoCamera(controller.lesson), missing == true)
            XCTAssertTrue(controller.isRecordingLesson)
        }

        XCTAssertFalse(PresentLessonText.saysNoCamera(PresentLessonStatus(state: .idle, cameraMissing: true)))
        XCTAssertEqual(mac.commands.map(\.action), [.start], "the iPad asks the Mac for nothing because of it")
    }

    /// Over the real editor, upright and sideways: "No camera" comes and goes without moving the REC badge, the Frozen
    /// badge, the tools or the page, is smaller than the badge, keeps off the palette on every edge, lets touches
    /// through to the page, and leaves a microphone warning as it was. Saved as pictures for the README, into
    /// `EP230_SHOTS_DIR` when it is set (pass `TEST_RUNNER_EP230_SHOTS_DIR`). Synthetic worksheet and names only.
    func testNoCameraSitsByTheBadgeAndDisturbsNothing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ep230-\(UUID().uuidString)", isDirectory: true)
        let suite = "EmberPadTests.EP230.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = try LibraryStore(root: root.appendingPathComponent("Library", isDirectory: true))
        let imported = try await store.importPDF(
            data: PageNavigationScreenshotTests.worksheet(title: "Synthetic Worksheet", pages: 3),
            source: try SourcePath(classFolder: "Demo A", relativePath: "Synthetic Worksheet.pdf"), pageCount: 3)
        let library = LibraryController(store: store, inbox: root.appendingPathComponent("Inbox", isDirectory: true))
        await library.refresh()

        let mac = FakeRecordingMac(boyaConnected: true)
        let presentation = PresentationState()
        presentation.mainSceneActive = true
        let present = presentation.present
        controllers.append(present)
        let credential = try PairingCredential.generate()
        present.credential = { credential }
        present.connect = { _, _ in try await mac.connect() }
        let tools = ToolState(defaults: defaults)
        let host = UIHostingController(rootView: NavigationStack {
            EditorScreen(documentID: imported.id, library: library, presentation: presentation, tools: tools)
        }.tint(Theme.tint).modifier(PresentLessonChrome(present: present, presentation: presentation)))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication })
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.rootViewController = nil
            window.isHidden = true
            UserDefaults.standard.removeObject(forKey: LastWorksheet.defaultsKey)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        try await waitUntil(timeout: 30) { library.liveSession(for: imported.id) != nil }
        present.start()
        try await waitUntil { present.light == .connected && present.lesson != nil }
        try await settle(1.5)

        // A start in the future keeps the badge's time at 0:00, so only what is meant to change does.
        let started = Date().addingTimeInterval(3_600)
        func say(_ missing: Bool?, warning: String? = nil, state: PresentLessonStatus.State = .recording) async throws {
            let status = PresentLessonStatus(state: state, startedAt: started, micName: "BOYA BY-M1", warning: warning, cameraMissing: missing)
            mac.host.setLessonStatus(status)
            try await waitUntil { present.lesson == status }
            try await settle(0.6)
        }

        let upright = window.bounds
        for orientation in ["portrait", "landscape"] {
            if orientation == "landscape" {
                // The simulator refuses to rotate in Windowed Apps mode (EP54): the window is turned and laid out sideways.
                window.transform = CGAffineTransform(rotationAngle: -.pi / 2)
                window.bounds = CGRect(x: 0, y: 0, width: upright.height, height: upright.width)
                window.center = CGPoint(x: upright.midX, y: upright.midY)
                try await settle(1.5)
            }
            try await say(nil, state: .idle)
            let bare = try Pixels(picture(of: window))
            try await say(false)
            let badge = try Pixels(picture(of: window))
            let badgeFrame = try XCTUnwrap(badge.changed(from: bare), "\(orientation): the REC badge shows")

            try await say(true)
            let shown = picture(of: window)
            try save(shown, "ipad-no-camera-\(orientation)", variable: "EP230_SHOTS_DIR")
            let label = try XCTUnwrap(try Pixels(shown).changed(from: badge), "\(orientation): No camera shows")
            XCTAssertLessThanOrEqual(label.maxY, badgeFrame.maxY, orientation)
            XCTAssertLessThan(label.height, badgeFrame.height, "\(orientation): smaller than the badge")
            XCTAssertLessThan(label.width, 110, "\(orientation): nothing else moved: only the words' own place changed")
            XCTAssertLessThan(label.minY - badgeFrame.minY, 1, "\(orientation): above the badge")
            XCTAssertGreaterThan(label.maxY, badgeFrame.minY - 12, "\(orientation): against the badge")

            // A touch on the words lands on what it would land on without them.
            let spot = CGPoint(x: label.midX, y: label.midY)
            let touched = window.hitTest(spot, with: nil)
            try await say(false)
            XCTAssertNil(try Pixels(picture(of: window)).changed(from: badge), "\(orientation): gone without a trace")
            XCTAssertNotNil(touched)
            XCTAssertTrue(touched === window.hitTest(spot, with: nil), "\(orientation): touches go through to the page")

            // The palette in the middle of each edge.
            for dock in [ToolbarDock.bottom, .leading, .trailing, .top] {
                tools.setToolbarPosition(dock, along: 0.5)
                try await settle(0.8)
                let row = try XCTUnwrap(toolRowFrame(in: window))
                XCTAssertFalse(row.intersects(label), "\(orientation), palette \(dock): \(row) \(label)")
                if dock == .bottom {
                    try await say(true)
                    try save(picture(of: window), "ipad-no-camera-\(orientation)-palette-below", variable: "EP230_SHOTS_DIR")
                    try await say(false)
                }
            }

            // With the longest microphone warning and the class view frozen, both stay exactly where they are.
            let warning = "Microphone disconnected: no sound is coming in"
            presentation.setFrozen(true)
            try await say(false, warning: warning)
            let warned = try Pixels(picture(of: window))
            try await say(true, warning: warning)
            let both = picture(of: window)
            try save(both, "ipad-no-camera-\(orientation)-microphone-warning", variable: "EP230_SHOTS_DIR")
            let beside = try XCTUnwrap(try Pixels(both).changed(from: warned), orientation)
            XCTAssertEqual(beside.minX, label.minX, accuracy: 2, orientation)
            XCTAssertEqual(beside.minY, label.minY, accuracy: 2, orientation)
            XCTAssertEqual(beside.maxX, label.maxX, accuracy: 2, orientation)
            XCTAssertEqual(beside.maxY, label.maxY, accuracy: 2, orientation)
            presentation.setFrozen(false)
        }
        try await library.close(imported.id)
    }

    private func settle(_ seconds: Double) async throws { try await Task.sleep(for: .seconds(seconds)) }

    private func picture(of window: UIWindow) -> UIImage {
        UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
    }

    private func toolRowFrame(in window: UIWindow) -> CGRect? {
        func views(in view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views(in: $0) } }
        return views(in: window).lazy.compactMap { $0 as? ToolbarDragHandle.InstallerView }.first { $0.drag.view === window }
            .map { $0.convert($0.bounds, to: window) }
    }

    /// A picture's pixels, one a point, to find where two pictures differ.
    private struct Pixels {
        let width: Int, height: Int
        var bytes: [UInt8]

        init(_ image: UIImage) throws {
            width = Int(image.size.width)
            height = Int(image.size.height)
            bytes = [UInt8](repeating: 0, count: width * height * 4)
            let cgImage = try XCTUnwrap(image.cgImage)
            let (w, h) = (width, height)
            try bytes.withUnsafeMutableBytes { buffer in
                let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }

        /// The smallest rectangle holding every point that is clearly different, nil when none is.
        func changed(from other: Pixels) -> CGRect? {
            guard width == other.width, height == other.height else { return CGRect(x: 0, y: 0, width: width, height: height) }
            var found: CGRect?
            for y in 0..<height {
                for x in 0..<width {
                    let at = (y * width + x) * 4
                    guard (0..<3).contains(where: { abs(Int(bytes[at + $0]) - Int(other.bytes[at + $0])) > 12 }) else { continue }
                    let point = CGRect(x: x, y: y, width: 1, height: 1)
                    found = found?.union(point) ?? point
                }
            }
            return found
        }
    }

    // MARK: Pictures

    /// The Sharing menu's lesson rows before and while recording, and the REC badge, for the README and the PR. Saved
    /// as attachments, and into `EP129_SHOTS_DIR` when it is set (pass `TEST_RUNNER_EP129_SHOTS_DIR`).
    func testCapturesTheLessonControls() async throws {
        let mac = FakeRecordingMac(boyaConnected: true)
        let controller = try await presenting(to: mac)
        try await waitUntil { controller.lesson != nil }
        try await capture(controller, "ipad-start-lesson")
        controller.startLesson()
        try await waitUntil { controller.isRecordingLesson }
        try await capture(controller, "ipad-end-lesson")

        let start = Date(timeIntervalSince1970: 1_794_700_000)
        let recording = PresentLessonStatus(state: .recording, startedAt: start, micName: "BOYA BY-M1")
        var warned = recording
        warned.warning = "Microphone silent for 3 minutes"
        let badges = VStack(alignment: .leading, spacing: 12) {
            PresentLessonBadgeLabel(lesson: recording, now: start.addingTimeInterval(23 * 60 + 41))
            PresentLessonBadgeLabel(lesson: warned, now: start.addingTimeInterval(41 * 60))
        }
        .padding(20)
        .background(Color.white)
        let renderer = ImageRenderer(content: badges)
        renderer.scale = 2
        try save(try XCTUnwrap(renderer.uiImage), "ipad-rec-badge")
    }

    private func capture(_ controller: PresentController, _ name: String) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication })
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 420, height: 400)
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = UIHostingController(rootView: List { PresentOnMacRows(present: controller) }.tint(Theme.tint))
        window.isHidden = false
        try await Task.sleep(for: .milliseconds(600))
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        window.isHidden = true
        try save(image, name)
    }

    private func save(_ image: UIImage, _ name: String, variable: String = "EP129_SHOTS_DIR") throws {
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = ProcessInfo.processInfo.environment[variable] {
            try XCTUnwrap(image.pngData()).write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
    }

    // MARK: Helpers

    static func record(role: DocumentRole) throws -> DocumentRecord {
        let title = role == .student ? "Synthetic Worksheet" : "Synthetic Answers"
        let publication = try Publication(subject: "Synthetic Subject", classTag: "SYN 1", paperKey: PaperKey(rawValue: "synthetic-lesson"),
                                          role: role, title: title)
        let data = Data("synthetic \(role.rawValue)".utf8)
        let entry = try ManifestEntry(source: SourcePath(classFolder: "Synthetic Subject", relativePath: "\(role.rawValue).pdf"),
                                      sha256: ContentHash.digest(data), size: Int64(data.count), modifiedAt: Date(),
                                      publication: publication)
        return DocumentRecord(source: entry, pageCount: 1, importedAt: Date(timeIntervalSince1970: 0))
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// A Mac end in memory: a wire session of `versions` handing PRESENT payloads to a real `PresentHost`, whose lesson
/// commands a stand-in recorder answers as the Companion does.
final class FakeRecordingMac: @unchecked Sendable {
    let host: PresentHost
    private let versions: ClosedRange<UInt16>
    private let lock = NSLock()
    private var received: [PresentLessonCommand] = []
    private var named: [PresentLessonDocument?] = []

    init(boyaConnected: Bool, versions: ClosedRange<UInt16> = WireProtocol.supportedVersions) {
        self.versions = versions
        let box = HostBox()
        let log = Log()
        host = PresentHost(onChange: { scene, _ in log.saw(scene.document) }, onLesson: { command in
            log.got(command)
            let status: PresentLessonStatus = switch command.action {
            case .start where !boyaConnected:
                PresentLessonStatus(state: .needsMicChoice, message: "The BOYA microphone is not connected.", handledCommand: command.id)
            case .start:
                PresentLessonStatus(state: .recording, startedAt: Date(), micName: "BOYA BY-M1", handledCommand: command.id)
            case .startWithBuiltInMic:
                PresentLessonStatus(state: .recording, startedAt: Date(), micName: "MacBook Pro Microphone", micIsFallback: true,
                                    handledCommand: command.id)
            case .end:
                PresentLessonStatus(state: .idle, handledCommand: command.id)
            }
            box.host?.setLessonStatus(status)
        })
        box.host = host
        log.owner = self
    }

    var commands: [PresentLessonCommand] { lock.withLock { received } }
    var documents: [PresentLessonDocument?] { lock.withLock { named } }

    fileprivate func record(_ command: PresentLessonCommand) { lock.withLock { received.append(command) } }
    fileprivate func record(_ document: PresentLessonDocument?) {
        lock.withLock { if named.last != .some(document) || named.isEmpty { named.append(document) } }
    }

    private final class HostBox: @unchecked Sendable { weak var host: PresentHost? }
    private final class Log: @unchecked Sendable {
        weak var owner: FakeRecordingMac?
        func got(_ command: PresentLessonCommand) { owner?.record(command) }
        func saw(_ document: PresentLessonDocument?) { owner?.record(document) }
    }

    func connect() async throws -> any WireTransport {
        let (client, server) = InMemoryWireTransport.pair(capacity: 1 << 20)
        let host = self.host
        let versions = self.versions
        Task { await Self.serve(server, host: host, versions: versions) }
        return client
    }

    private final class Link: PresentReplying, @unchecked Sendable {
        let replies: AsyncStream<Data>.Continuation
        private let lock = NSLock()
        private var version = WireProtocol.presentVersion
        var presentVersion: UInt16 {
            get { lock.withLock { version } }
            set { lock.withLock { version = newValue } }
        }
        init(_ replies: AsyncStream<Data>.Continuation) { self.replies = replies }
        func reply(_ payload: Data) { replies.yield(WireCodec.encode(.presentReply(payload))) }
        func close() { replies.finish() }
    }

    private struct NoContent: WireContentProvider {
        struct Missing: Error {}
        func manifest() throws -> Manifest { throw Missing() }
        func file(for hash: ContentHash) throws -> (any WireFile)? { nil }
    }

    private static func serve(_ transport: InMemoryWireTransport, host: PresentHost, versions: ClosedRange<UInt16>) async {
        var session = WireServerSession(provider: NoContent(), versions: versions, now: .now)
        let (outgoing, continuation) = AsyncStream.makeStream(of: Data.self)
        let link = Link(continuation)
        let writer = Task {
            for await bytes in outgoing { try? await transport.send(bytes) }
            await transport.close()
        }
        do {
            while let bytes = try await transport.receive() {
                var input = bytes
                repeat {
                    let out = session.receive(input, now: .now)
                    input = Data()
                    if !out.outbound.isEmpty { continuation.yield(out.bytes) }
                    for case .ready(let version) in out.events { link.presentVersion = version }
                    for case .present(let payload) in out.events { host.received(payload, on: link) }
                    if out.closeTransport { break }
                } while session.hasPendingInput
            }
        } catch {}
        host.closed(link)
        continuation.finish()
        await writer.value
    }
}
