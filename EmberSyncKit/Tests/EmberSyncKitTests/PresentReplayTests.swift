import CoreGraphics
import Foundation
import Testing
@testable import EmberSyncKit

/// EP211: the lesson recording replays the scene by the iPad's capture times, not by when updates arrive. Every stroke
/// here is synthetic; the iPad's clock reads 1000 s less than the Mac's.
@Suite struct PresentReplayTests {
    /// Updates captured 0.1 s apart that arrive together are shown at their capture times, and a stroke in progress
    /// grows between them.
    @Test func heldBackUpdatesAreShownWhenTheyWereCaptured() {
        let replay = PresentReplay()
        var iPad = Sender()
        replay.record(iPad.send(.begin(id: 1, pageIndex: 0, rgba: [0, 0, 0, 1], width: 2, points: points(0..<4)), at: 10, arrives: 10),
                      status: .connected, at: 10)
        // Captured at 10.1, 10.2 and 10.3; all arrive at 10.5.
        for (index, time) in [10.1, 10.2, 10.3].enumerated() {
            replay.record(iPad.send(.extend(id: 1, keep: 4 * (index + 1), points: points(0..<4)), at: time, arrives: 10.5),
                          status: .connected, at: 10.5)
        }
        // Times a little past each capture: the iPad's clock is converted, not exact.
        #expect(count(replay.shown(at: 10.001)) == 4)
        #expect(count(replay.shown(at: 10.06)) == 6, "part of the way to the next update")
        #expect(count(replay.shown(at: 10.101)) == 8)
        #expect(count(replay.shown(at: 10.201)) == 12)
        #expect(count(replay.shown(at: 10.4)) == 16)
        #expect(replay.shown(at: 9.9).scene == nil, "nothing before the first scene")
        #expect(replay.shown(at: 10.03).mark != replay.shown(at: 10.08).mark, "a growing stroke is a change")
        #expect(replay.shown(at: 10.31).mark == replay.shown(at: 10.4).mark, "nothing changes after the last scene")
    }

    /// A stroke sent in one large piece after a pause grows only over `maxSpread` before it, not across the pause.
    @Test func growthAfterAPauseIsSpreadOverAtMostMaxSpread() {
        let replay = PresentReplay()
        var iPad = Sender()
        replay.record(iPad.send(.begin(id: 1, pageIndex: 0, rgba: [0, 0, 0, 1], width: 2, points: points(0..<10)), at: 10, arrives: 10),
                      status: .connected, at: 10)
        replay.record(iPad.send(.extend(id: 1, keep: 10, points: points(0..<10)), at: 12, arrives: 12), status: .connected, at: 12)
        let start = 12 - PresentReplay.maxSpread
        #expect(count(replay.shown(at: start - 0.1)) == 10)
        #expect(count(replay.shown(at: start + PresentReplay.maxSpread * 0.55)) == 15)
        #expect(count(replay.shown(at: 12.001)) == 20)
    }

    /// The predicted points at a stroke's end are replaced by the next update: the stroke grows from where both agree,
    /// and is never drawn shorter than it was.
    @Test func aReplacedPredictionGrowsFromWhereBothAgree() {
        let replay = PresentReplay()
        var iPad = Sender()
        replay.record(iPad.send(.begin(id: 1, pageIndex: 0, rgba: [0, 0, 0, 1], width: 2, points: points(0..<4)), at: 10, arrives: 10),
                      status: .connected, at: 10)
        // The last two of the four were predicted; ten real points replace them.
        replay.record(iPad.send(.extend(id: 1, keep: 2, points: points(50..<60)), at: 10.2, arrives: 10.2), status: .connected, at: 10.2)
        #expect(count(replay.shown(at: 10.05)) == 4, "not shorter than it was")
        let grown = replay.shown(at: 10.15).scene?.live.first?.stroke.points
        #expect(grown == points(0..<2).points + points(50..<57).points)
        #expect(count(replay.shown(at: 10.201)) == 12)
    }

    /// A change with no update (the link dropped) keeps the time of the scene before it, and old scenes are let go.
    @Test func aStatusChangeKeepsTheSceneTimeAndOldScenesGo() {
        let replay = PresentReplay()
        var iPad = Sender()
        let scene = iPad.send(.begin(id: 1, pageIndex: 0, rgba: [0, 0, 0, 1], width: 2, points: points(0..<4)), at: 10, arrives: 10.2)
        replay.record(scene, status: .connected, at: 10.2)
        replay.record(scene, status: .reconnecting, at: 13)
        #expect(replay.shown(at: 10.3).status == .reconnecting)
        replay.record(PresentScene(), status: .off, at: 20)
        #expect(replay.shown(at: 19.9).status == .reconnecting, "the scene shown then is kept")
        #expect(replay.shown(at: 20).status == .off)
    }

    private func points(_ range: Range<Int>) -> PresentPoints {
        PresentPoints(range.map { CGPoint(x: Double($0), y: 0) })
    }

    private func count(_ shown: PresentReplay.Shown) -> Int {
        shown.scene?.live.first?.stroke.points.count ?? 0
    }

    /// The host's scene as one iPad's updates reach it.
    private struct Sender {
        var scene = PresentScene()
        var seq: UInt64 = 0

        mutating func send(_ live: PresentLiveChange, at time: TimeInterval, arrives: TimeInterval) -> PresentScene {
            var update = PresentUpdate(seq: seq)
            update.reset = seq == 0
            update.time = time - 1_000
            update.live = [live]
            seq += 1
            _ = scene.apply(update, arrival: arrives)
            return scene
        }
    }
}
