import UIKit
import EmberSyncKit

/// EP195: the recording column of a Recording Pages worksheet, drawn over the worksheet on the iPad only.
///
/// It marks, on the iPad's screen, the column that the lesson recording shows at full size in the talk-over video
/// (`RecordingColumn`): a dashed outline round it and a light wash over the rest of the worksheet view. It sits over the
/// PDF view in the worksheet's own view, fixed to the screen, so it stays where it is while the page scrolls or zooms,
/// as the column stays in the recording. It is not paper, ink or a page overlay, so nothing of it reaches the class
/// view, Present on Mac or the lesson recording, which draw only the pages and their ink.
///
/// EP214: a grip at its top left corner moves it, so the teacher puts the box over the writing instead of zooming and
/// scrolling the page into it. It only moves: it is always the TikTok outline's own size. A double tap on the grip puts
/// it back where it starts. The grip sits outside the column where there is room and takes a finger or the Pencil;
/// everywhere else, the column itself included, it takes no touches, so the Pencil writes and fingers scroll through
/// it. The lesson recording frames the whole worksheet view and the talk-over tool fits all the ink, so a moved column
/// still marks writing that shows at full size.
final class RecordingColumnGuide: UIView {
    static let identifier = "RecordingColumnGuide"
    static let moveIdentifier = "RecordingColumnGuide.Move"
    /// The outline: the system blue the app's controls use, never an ink colour, so it is not mistaken for writing.
    static let outlineColor = UIColor.systemBlue
    static let outlineWidth: CGFloat = 2
    static let dashPattern: [NSNumber] = [10, 6]
    /// Over the paper outside the column, so the area to write in reads at a glance.
    static let washColor = UIColor.systemGray.withAlphaComponent(0.16)
    /// The grip as drawn, and the least a finger has to reach (Apple's 44 points).
    static let gripSize = CGSize(width: 64, height: 24)
    static let touchSize: CGFloat = 44
    /// Between the grip and the outline.
    static let handleGap: CGFloat = 4

    private let wash = CAShapeLayer()
    private let outline = CAShapeLayer()
    /// EP214: the grip that moves the column. Internal for tests.
    let moveHandle = RecordingColumnHandle(symbol: "arrow.up.and.down.and.arrow.left.and.right")

    /// The column in this view's points, as last laid out; nil when the view has no size.
    private(set) var column: CGRect?

    /// The paper's left and right edges in this view's points at the worksheet's notes fit (`RecordingColumn.paperEdges`),
    /// so the column starts on the paper; nil before the worksheet has laid out.
    var paper: ClosedRange<CGFloat>? {
        didSet { if paper != oldValue { setNeedsLayout() } }
    }

    /// EP214: where the column has been moved to (`RecordingOutlineSetting.placement`); nil where it starts.
    var placement: RecordingColumnPlacement? {
        didSet { if placement != oldValue { setNeedsLayout() } }
    }

    /// EP214: called with the new placement when a drag on the grip ends, or nil when a double tap puts it back.
    var onPlace: ((RecordingColumnPlacement?) -> Void)?

    /// The column as a drag on the grip began.
    private var dragStart: CGRect?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        accessibilityIdentifier = Self.identifier
        wash.fillRule = .evenOdd
        outline.fillColor = nil
        outline.lineWidth = Self.outlineWidth
        outline.lineDashPattern = Self.dashPattern
        layer.addSublayer(wash)
        layer.addSublayer(outline)
        moveHandle.accessibilityIdentifier = Self.moveIdentifier
        moveHandle.accessibilityLabel = "Move TikTok outline"
        moveHandle.accessibilityHint = "Drag to move the box. Double tap to put it back."
        addSubview(moveHandle)
        moveHandle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(movePanned(_:))))
        let reset = UITapGestureRecognizer(target: self, action: #selector(resetTapped))
        reset.numberOfTapsRequired = 2
        moveHandle.addGestureRecognizer(reset)
        applyColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _: UITraitCollection) in self.applyColors() }
    }

    required init?(coder: NSCoder) { nil }

    /// EP214: only the grip takes a touch. Everything else, the column included, goes through to the page.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        !moveHandle.isHidden && moveHandle.point(inside: convert(point, to: moveHandle), with: event)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The worksheet view's bounds are what the recording frames, and this view covers exactly that.
        column = dragColumn ?? RecordingColumn.viewColumn(viewSize: bounds.size, paper: paper, placement: placement)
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
            layoutGrip(around: column)
        } else {
            wash.path = nil
            outline.path = nil
        }
        moveHandle.isHidden = column == nil
        CATransaction.commit()
    }

    /// The grip at the column's left edge, above its top, or below its bottom, or else just inside its top. Not at the
    /// middle of the top edge: the tool palette floats at the top of the worksheet's middle, over everything under it.
    private func layoutGrip(around column: CGRect) {
        let grip = Self.gripSize, gap = Self.handleGap
        let gripY: CGFloat
        if column.minY - gap - grip.height >= bounds.minY {
            gripY = column.minY - gap - grip.height
        } else if column.maxY + gap + grip.height <= bounds.maxY {
            gripY = column.maxY + gap
        } else {
            gripY = column.minY + gap
        }
        moveHandle.frame = CGRect(x: column.minX, y: gripY, width: grip.width, height: grip.height)
    }

    // MARK: - EP214 moving

    /// The column while the grip is dragged, already kept inside its area.
    private var dragColumn: CGRect?

    /// A drag on the grip, `translation` from where it began. Internal for tests.
    func move(_ state: UIGestureRecognizer.State, by translation: CGPoint) {
        switch state {
        case .began:
            dragStart = column
        case .changed, .ended:
            guard let start = dragStart ?? column,
                  let placed = place(start.offsetBy(dx: translation.x, dy: translation.y)) else { return }
            dragColumn = placed
            setNeedsLayout()
            layoutIfNeeded()
            guard state == .ended else { return }
            let placement = RecordingColumn.placement(ofViewColumn: placed, viewSize: bounds.size)
            dragStart = nil
            dragColumn = nil
            self.placement = placement
            // Laid out from the placement kept, so the column is exactly the one every other worksheet works out.
            layoutIfNeeded()
            onPlace?(placement)
        default:
            dragStart = nil
            dragColumn = nil
            setNeedsLayout()
        }
    }

    /// A double tap on the grip: back where the column starts. Internal for tests.
    func resetPlacement() {
        dragStart = nil
        dragColumn = nil
        placement = nil
        onPlace?(nil)
        setNeedsLayout()
    }

    /// `rect`, the column moved, kept inside the column's area at the column's own size.
    private func place(_ rect: CGRect) -> CGRect? {
        let size = bounds.size
        guard let area = RecordingColumn.area(viewSize: size, paper: paper),
              let column = RecordingColumn.recordedColumn(viewSize: size, paper: paper) else { return nil }
        let placement = RecordingColumn.placement(ofViewColumn: rect, viewSize: size)
        return RecordingColumn.toView(RecordingColumn.placed(placement, column: column, in: area), viewSize: size)
    }

    @objc private func movePanned(_ pan: UIPanGestureRecognizer) {
        move(pan.state, by: pan.translation(in: self))
    }

    @objc private func resetTapped() { resetPlacement() }

    private func applyColors() {
        wash.fillColor = Self.washColor.resolvedColor(with: traitCollection).cgColor
        outline.strokeColor = Self.outlineColor.resolvedColor(with: traitCollection).cgColor
    }
}

/// EP214: the column's grip: a small blue pill with a symbol, whose touch area reaches at least 44 points each way.
final class RecordingColumnHandle: UIView {
    private let image = UIImageView()

    init(symbol: String) {
        super.init(frame: .zero)
        isAccessibilityElement = true
        accessibilityTraits = .button
        backgroundColor = RecordingColumnGuide.outlineColor
        layer.cornerCurve = .continuous
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.18
        layer.shadowRadius = 3
        layer.shadowOffset = CGSize(width: 0, height: 1)
        image.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
        image.tintColor = .white
        image.contentMode = .center
        addSubview(image)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = min(bounds.width, bounds.height) / 2
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: layer.cornerRadius).cgPath
        image.frame = bounds
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let reach = RecordingColumnGuide.touchSize
        return bounds.insetBy(dx: min(0, (bounds.width - reach) / 2), dy: min(0, (bounds.height - reach) / 2)).contains(point)
    }
}
