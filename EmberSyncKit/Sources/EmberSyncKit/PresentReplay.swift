import CoreGraphics
import Foundation

/// The lesson recording's picture, replayed by the iPad's capture times a fixed delay behind (EP211). While the teacher
/// writes, the iPad's updates often reach the Mac held back and then several at once (holes of 0.1 to 0.5 s, some
/// longer). Drawn as they arrived, each held-back piece of a stroke landed in one frame, and the recording showed ink in
/// jumps. Every scene is kept here with the time the iPad captured it (`PresentScene.captured`); the recorder draws the
/// scene as it was at a playhead `delay` behind and stamps the frame at that time, so the picture stays with the sound.
/// Between two scenes, a stroke in progress grows evenly from the one to the other, over at most `maxSpread` before the
/// later one: a stroke the iPad itself sent in one larger piece is spread over the time it was drawn in.
///
/// Only the recording replays; the projector and the class's live view draw each update as it arrives. Thread-safe:
/// the link host records each scene on its own queue, and the recorder reads on the main thread.
public final class PresentReplay: @unchecked Sendable {
    /// How far behind the iPad the lesson recording draws. Longer than nearly every hole Wi-Fi leaves while the teacher
    /// writes, so the updates of a hole have all arrived by the time it is drawn. Never seen in the file: each frame is
    /// stamped at the time it shows.
    public static let delay: TimeInterval = 1
    /// The longest a stroke's growth between two scenes is spread over, before the later one: a pen held still and then
    /// moved does not creep across the pause.
    public static let maxSpread: TimeInterval = 0.5
    /// Scenes are kept this long after they are recorded, so End lesson can still play out its last `delay`.
    static let kept: TimeInterval = delay + 2
    static let maxScenes = 1_024

    public struct Shown: Sendable {
        /// Nil before anything was presented.
        public var scene: PresentScene?
        public var status: PresentHost.Status
        /// Changes whenever what is shown changes.
        public var mark: Mark
    }

    public struct Mark: Equatable, Sendable {
        var scene: UInt64
        var grown: Int
    }

    private struct Kept {
        var time: TimeInterval
        var serial: UInt64
        var scene: PresentScene
        var status: PresentHost.Status
    }

    private let lock = NSLock()
    private var kept: [Kept] = []
    private var serial: UInt64 = 0

    public init() {}

    /// The host's scene and status after an update, or after its status changed, at Mac time `now`. A scene is kept from
    /// when the iPad captured its last update; a change with no new update keeps the time of the scene before it.
    public func record(_ scene: PresentScene, status: PresentHost.Status, at now: TimeInterval) {
        lock.withLock {
            var time = min(scene.captured ?? now, now)
            if let last = kept.last { time = max(time, last.time) }
            serial &+= 1
            kept.append(Kept(time: time, serial: serial, scene: scene, status: status))
            // The scene shown at the oldest time still wanted stays; those before it go.
            let oldest = now - Self.kept
            var drop = 0
            while drop + 1 < kept.count, kept[drop + 1].time <= oldest { drop += 1 }
            drop = max(drop, kept.count - Self.maxScenes)
            if drop > 0 { kept.removeFirst(drop) }
        }
    }

    /// What was shown at Mac time `time`: the last scene captured by then, with its strokes in progress grown part of the
    /// way to the next scene's.
    public func shown(at time: TimeInterval) -> Shown {
        lock.withLock {
            guard let index = kept.lastIndex(where: { $0.time <= time }) else {
                return Shown(scene: nil, status: .off, mark: Mark(scene: 0, grown: 0))
            }
            let now = kept[index]
            guard index + 1 < kept.count else { return Shown(scene: now.scene, status: now.status, mark: Mark(scene: now.serial, grown: 0)) }
            let next = kept[index + 1]
            let start = max(now.time, next.time - Self.maxSpread)
            guard next.time > start, time > start else {
                return Shown(scene: now.scene, status: now.status, mark: Mark(scene: now.serial, grown: 0))
            }
            let part = min((time - start) / (next.time - start), 1)
            var scene = now.scene
            var grown = 0
            for (id, stroke) in now.scene.live {
                guard let later = next.scene.live.first(where: { $0.id == id })?.stroke, later.pageIndex == stroke.pageIndex
                else { continue }
                // A stroke's samples are only ever added to, but the predicted points at its end are replaced each time:
                // it grows from where the two agree, and is never drawn shorter than it was.
                let agreed = zip(stroke.points, later.points).prefix { $0 == $1 }.count
                let count = agreed + Int(Double(later.points.count - agreed) * part)
                guard count > stroke.points.count else { continue }
                scene.showLive(id, points: Array(later.points.prefix(count)))
                grown += count
            }
            return Shown(scene: scene, status: now.status, mark: Mark(scene: now.serial, grown: grown))
        }
    }
}
