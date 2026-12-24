import SwiftUI

/// EP227: "New ink (beta)", whether finished ink is drawn by EmberPad's own engine where the app has it: PDF export,
/// the ink backup's PDFs and the class view, so far. Off until the teacher switches it on, and kept on
/// this iPad. Off, everything is drawn by PencilKit, as it was before the switch existed. It never changes what is written
/// or saved.
enum NewInkSetting {
    static let defaultsKey = "newInk.v1"
    static let menuTitle = "New ink (beta)"
    static let menuIdentifier = "NewInkToggle"

    /// Safe to read off the main actor, where exports are drawn.
    static func isOn(_ defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: defaultsKey) }
}

/// More's New ink row: a switch with a checkmark, in a section of its own.
struct NewInkRow: View {
    @AppStorage(NewInkSetting.defaultsKey) private var isOn = false

    var body: some View {
        Section {
            Toggle(isOn: $isOn) { Label(NewInkSetting.menuTitle, systemImage: "scribble.variable") }
                .accessibilityIdentifier(NewInkSetting.menuIdentifier)
        }
    }
}
