import Foundation
import Observation
import SwiftUI

/// EP209: the TikTok outline, More's switch that shows the recording column (`RecordingColumnGuide`, EP195) over every
/// worksheet, notes and PDF, not only over Recording Pages, so the teacher can record a talk-over on any page.
///
/// It is the same guide, drawn by the same view from the same `RecordingColumn` geometry, so it is where the column is
/// in the lesson recording at any zoom or scroll, and like it it is a view over the worksheet on the iPad only: it is not
/// paper, ink or a page overlay, so the class view, Present on Mac, the lesson recording, exports and the synced ink
/// never show it. It changes nothing on a page. The switch is kept on this iPad through `UserDefaults`, for every
/// worksheet and launch, until it is switched off. Recording Pages, and a Teach (Recording) page in view, show the
/// column whether it is on or off.
@MainActor
@Observable
final class RecordingOutlineSetting {
    static let defaultsKey = "recordingOutline.v1"
    /// More's row.
    static let menuTitle = "TikTok outline"
    static let menuSymbol = "rectangle.dashed"
    static let menuIdentifier = "TikTokOutlineToggle"
    /// Posted, with the setting as its object, whenever `isOn` changes, so every open worksheet follows at once.
    static let didChange = Notification.Name("EmberPad.RecordingOutlineSetting.didChange")

    /// The one every worksheet on this iPad follows.
    static let shared = RecordingOutlineSetting()

    var isOn: Bool {
        didSet {
            guard isOn != oldValue else { return }
            defaults.set(isOn, forKey: Self.defaultsKey)
            NotificationCenter.default.post(name: Self.didChange, object: self)
        }
    }

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isOn = defaults.bool(forKey: Self.defaultsKey)
    }
}

/// More's TikTok outline row: a switch with a checkmark, in a section of its own.
struct RecordingOutlineRow: View {
    @Bindable var setting: RecordingOutlineSetting

    var body: some View {
        Section {
            Toggle(isOn: $setting.isOn) {
                Label(RecordingOutlineSetting.menuTitle, systemImage: RecordingOutlineSetting.menuSymbol)
            }
            .accessibilityIdentifier(RecordingOutlineSetting.menuIdentifier)
        }
    }
}
