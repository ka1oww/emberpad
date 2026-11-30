import UIKit
import EmberSyncKit

/// EP195: the recording column of a Recording Pages worksheet, drawn over the worksheet on the iPad only.
///
/// It marks, on the iPad's screen, the column that the lesson recording shows at full size in the talk-over video
/// (`RecordingColumn`): a dashed outline round it and a light wash over the rest of the worksheet view. It sits over the
/// PDF view in the worksheet's own view, fixed to the screen, so it stays where it is while the page scrolls or zooms,
/// as the column stays in the recording. It is not paper, ink or a page overlay, so nothing of it reaches the class
/// view, Present on Mac or the lesson recording, which draw only the pages and their ink. It takes no touches: the
/// Pencil and fingers reach the page through it.
final class RecordingColumnGuide: UIView {
    static let identifier = "RecordingColumnGuide"
    /// The outline: the system blue the app's controls use, never an ink colour, so it is not mistaken for writing.
    static let outlineColor = UIColor.systemBlue
    static let outlineWidth: CGFloat = 2
    static let dashPattern: [NSNumber] = [10, 6]
    /// Over the paper outside the column, so the area to write in reads at a glance.
    static let washColor = UIColor.systemGray.withAlphaComponent(0.16)

    private let wash = CAShapeLayer()
    private let outline = CAShapeLayer()

    /// The column in this view's points, as last laid out; nil when the view has no size.
    private(set) var column: CGRect?

    /// The paper's left and right edges in this view's points at the worksheet's notes fit (`RecordingColumn.paperEdges`),
    /// so the column starts on the paper; nil before the worksheet has laid out.
    var paper: ClosedRange<CGFloat>? {
        didSet { if paper != oldValue { setNeedsLayout() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        accessibilityIdentifier = Self.identifier
        wash.fillRule = .evenOdd
        outline.fillColor = nil
        outline.lineWidth = Self.outlineWidth
        outline.lineDashPattern = Self.dashPattern
        layer.addSublayer(wash)
        layer.addSublayer(outline)
        applyColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _: UITraitCollection) in self.applyColors() }
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The worksheet view's bounds are what the recording frames, and this view covers exactly that.
        column = RecordingColumn.viewColumn(viewSize: bounds.size, paper: paper)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        wash.frame = bounds
        outline.frame = bounds
        if let column {
            let washPath = UIBezierPath(rect: bounds)
            washPath.append(UIBezierPath(rect: column))
            wash.path = washPath.cgPath
            // Drawn just inside the column, so the outline itself never marks where writing would leave it.
            outline.path = UIBezierPath(rect: column.insetBy(dx: Self.outlineWidth / 2, dy: Self.outlineWidth / 2)).cgPath
        } else {
            wash.path = nil
            outline.path = nil
        }
        CATransaction.commit()
    }

    private func applyColors() {
        wash.fillColor = Self.washColor.resolvedColor(with: traitCollection).cgColor
        outline.strokeColor = Self.outlineColor.resolvedColor(with: traitCollection).cgColor
    }
}
