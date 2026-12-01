import SwiftUI
import PDFKit
import EmberSyncKit

/// Worksheet-local chrome state. Only the copy taking input can change it; no preference or ink state is stored.
@MainActor
final class WorksheetFocusMode: ObservableObject {
    @Published private(set) var active = false
    @Published private(set) var available = false
    private weak var renderer: PDFOverlayPageController?
    private var exitTask: Task<Void, Never>?
    private let renderers = NSHashTable<PDFOverlayPageController>.weakObjects()
    private(set) var normalPageTop: CGFloat = 0
    private(set) var normalSafeAreaTop: CGFloat = 0

    func register(_ renderer: PDFOverlayPageController) { renderers.add(renderer) }

    func show(_ renderer: PDFOverlayPageController) {
        guard renderer.isActive else { return }
        self.renderer = renderer
        refresh()
    }

    func refresh() {
        available = renderer?.allowsFocusMode == true
        guard active, !available else { return }
        // Navigation onto recording paper must restore the recording frame, but never during a Pencil touch.
        guard renderer?.pencilIsDown != true else {
            guard exitTask == nil else { return }
            exitTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(16))
                    guard let self else { return }
                    if self.renderer?.pencilIsDown != true {
                        self.exitTask = nil
                        self.refresh()
                        return
                    }
                }
            }
            return
        }
        setActive(false)
    }

    func toggle() {
        guard let renderer, !renderer.pencilIsDown, active || available else { return }
        setActive(!active)
    }

    private func setActive(_ active: Bool) {
        guard active != self.active else { return }
        if active, let renderer, let window = renderer.view.window {
            normalPageTop = renderer.pdfView.convert(.zero, to: window).y
            normalSafeAreaTop = window.safeAreaInsets.top
        }
        // Both copies resize together. Each removes its temporary inset on exit, even if the tutor flipped copies.
        for surface in renderers.allObjects { surface.prepareFocusLayout(entering: active) }
        self.active = active
    }
}

extension PDFOverlayPageController {
    @objc func focusTapped() { focusMode?.toggle() }
}

/// The only title-bar actions carried into Focus, inside the existing movable palette.
struct FocusPaletteControls: View {
    let shown: ClassCopy
    let hasTeacher: Bool
    let enabled: Bool
    let flip: () -> Void
    let undo: () -> Void
    let redo: () -> Void
    let exit: () -> Void

    var body: some View {
        if hasTeacher {
            Button(action: flip) { CopySwapLabel(shown: shown, compact: true) }
                .accessibilityIdentifier(CopyFlipText.buttonIdentifier)
                .accessibilityLabel(CopyFlipText.buttonLabel(shown: shown))
                .accessibilityValue(shown.title)
                .accessibilityHint(CopyFlipText.buttonHint)
                .disabled(!enabled)
        }
        action("Undo", symbol: "arrow.uturn.backward", perform: undo).disabled(!enabled)
        action("Redo", symbol: "arrow.uturn.forward", perform: redo).disabled(!enabled)
        action("Exit Focus mode", symbol: "arrow.down.right.and.arrow.up.left", perform: exit)
    }

    private func action(_ title: String, symbol: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: symbol)
                .font(.system(size: 21, weight: .light))
                .foregroundStyle(Theme.text2)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

/// NavigationSplitView owns the app's status-bar preference. Forward the worksheet's request to that root.
struct WorksheetFocusPreference: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

struct WorksheetFocusStatusBar: ViewModifier {
    @State private var hidden = false
    func body(content: Content) -> some View {
        content
            .onPreferenceChange(WorksheetFocusPreference.self) { hidden = $0 }
            .statusBarHidden(hidden)
    }
}
