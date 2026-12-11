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
/// EP214: it has two handles, a grip on its top edge that moves it and a corner that makes it smaller or larger (never
/// larger than it starts, and always its first shape), so the teacher puts the box over the writing instead of zooming
/// and scrolling the page into it. A double tap on the grip puts it back where it starts. The handles sit outside the
/// column where there is room and take a finger or the Pencil; everywhere else, the column itself included, it takes
/// no touches, so the Pencil writes and fingers scroll through it. The lesson recording frames the whole worksheet
/// view and the talk-over tool fits all the ink, so a moved column still marks writing that shows at full size.
final class RecordingColumnGuide: UIView {
    static let identifier = "RecordingColumnGuide"
    static let moveIdentifier = "RecordingColumnGuide.Move"
    static let resizeIdentifier = "RecordingColumnGuide.Resize"
    /// The outline: the system blue the app's controls use, never an ink colour, so it is not mistaken for writing.
    static let outlineColor = UIColor.systemBlue
    static let outlineWidth: CGFloat = 2
    static let dashPattern: [NSNumber] = [10, 6]
    /// Over the paper outside the column, so the area to write in reads at a glance.
    static let washColor = UIColor.systemGray.withAlphaComponent(0.16)
    /// The handles as drawn, and the least a finger has to reach (Apple's 44 points).
    static let gripSize = CGSize(width: 64, height: 24)
    static let cornerSize = CGSize(width: 28, height: 28)
    static let touchSize: CGFloat = 44
    /// Between a handle and the outline.
    static let handleGap: CGFloat = 4

    private let wash = CAShapeLayer()
    private let outline = CAShapeLayer()
    /// EP214: the grip that moves the column, and the corner that sizes it. Internal for tests.
    let moveHandle = RecordingColumnHandle(symbol: "arrow.up.and.down.and.arrow.left.and.right")
    let resizeHandle = RecordingColumnHandle(symbol: "arrow.up.left.and.arrow.down.right")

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

    /// EP214: called with the new placement when a drag on a handle ends, or nil when a double tap puts it back.
    var onPlace: ((RecordingColumnPlacement?) -> Void)?

    /// The column as a drag on a handle began.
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
        resizeHandle.accessibilityIdentifier = Self.resizeIdentifier
        resizeHandle.accessibilityLabel = "Resize TikTok outline"
        resizeHandle.accessibilityHint = "Drag to make the box smaller or larger."
        addSubview(moveHandle)
        addSubview(resizeHandle)
        moveHandle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(movePanned(_:))))
        resizeHandle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(resizePanned(_:))))
        let reset = UITapGestureRecognizer(target: self, action: #selector(resetTapped))
        reset.numberOfTapsRequired = 2
        moveHandle.addGestureRecognizer(reset)
        applyColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _: UITraitCollection) in self.applyColors() }
    }

    required init?(coder: NSCoder) { nil }

    /// EP214: only the handles take a touch. Everything else, the column included, goes through to the page.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        [moveHandle, resizeHandle].contains { !$0.isHidden && $0.point(inside: convert(point, to: $0), with: event) }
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
            layoutHandles(around: column)
        } else {
            wash.path = nil
            outline.path = nil
        }
        moveHandle.isHidden = column == nil
        resizeHandle.isHidden = column == nil
        CATransaction.commit()
    }

    /// The grip centred above the column's top edge, or below its bottom edge, or else just inside its top; the corner
    /// just outside its bottom right, or just inside it where the view ends there.
    private func layoutHandles(around column: CGRect) {
        let grip = Self.gripSize, corner = Self.cornerSize, gap = Self.handleGap
        let gripY: CGFloat
        if column.minY - gap - grip.height >= bounds.minY {
            gripY = column.minY - gap - grip.height
        } else if column.maxY + gap + grip.height <= bounds.maxY {
            gripY = column.maxY + gap
        } else {
            gripY = column.minY + gap
        }
        moveHandle.frame = CGRect(x: column.midX - grip.width / 2, y: gripY, width: grip.width, height: grip.height)
        let outsideX = column.maxX + gap + corner.width <= bounds.maxX
        let outsideY = column.maxY + gap + corner.height <= bounds.maxY
        resizeHandle.frame = CGRect(x: outsideX ? column.maxX + gap : column.maxX - gap - corner.width,
                                    y: outsideY ? column.maxY + gap : column.maxY - gap - corner.height,
                                    width: corner.width, height: corner.height)
    }

    // MARK: - EP214 moving and sizing

    /// The column while a handle is dragged, already kept inside its area and size.
    private var dragColumn: CGRect?

    /// A drag on the grip, `translation` from where it began. Internal for tests.
    func move(_ state: UIGestureRecognizer.State, by translation: CGPoint) {
        drag(state) { start in start.offsetBy(dx: translation.x, dy: translation.y) }
    }

    /// A drag on the corner, `translation` from where it began: the top left stays and the column keeps its shape,
    /// its size following the drag along its diagonal. Internal for tests.
    func resize(_ state: UIGestureRecognizer.State, by translation: CGPoint) {
        drag(state) { start in
            let diagonal = start.width * start.width + start.height * start.height
            guard diagonal > 0 else { return start }
            let scale = 1 + (translation.x * start.width + translation.y * start.height) / diagonal
            return CGRect(origin: start.origin, size: CGSize(width: start.width * scale, height: start.height * scale))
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

    private func drag(_ state: UIGestureRecognizer.State, to proposed: (CGRect) -> CGRect) {
        switch state {
        case .began:
            dragStart = column
        case .changed, .ended:
            guard let start = dragStart ?? column, let placed = place(proposed(start), keepingOrigin: start.origin) else { return }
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

    /// `rect` kept inside the column's area and sizes. A rect that had to be made smaller or larger keeps `origin`
    /// where it can, so the corner never moves the column's top left.
    private func place(_ rect: CGRect, keepingOrigin origin: CGPoint) -> CGRect? {
        let size = bounds.size
        guard let area = RecordingColumn.area(viewSize: size, paper: paper),
              let largest = RecordingColumn.recordedColumn(viewSize: size, paper: paper) else { return nil }
        let recorded = RecordingColumn.toRecorded(rect, viewSize: size)
        var sized = RecordingColumn.placed(RecordingColumnPlacement(centre: CGPoint(x: recorded.midX, y: recorded.midY),
                                                                    width: recorded.width), largest: largest, in: area)
        if abs(sized.width - recorded.width) > 0.001 {
            // Made smaller or larger than asked: from the same top left as asked.
            let corner = RecordingColumn.toRecorded(CGRect(origin: origin, size: .zero), viewSize: size).origin
            let anchored = CGRect(origin: corner, size: sized.size)
            sized = RecordingColumn.placed(RecordingColumnPlacement(centre: CGPoint(x: anchored.midX, y: anchored.midY),
                                                                    width: anchored.width), largest: largest, in: area)
        }
        return RecordingColumn.toView(sized, viewSize: size)
    }

    @objc private func movePanned(_ pan: UIPanGestureRecognizer) {
        move(pan.state, by: pan.translation(in: self))
    }

    @objc private func resizePanned(_ pan: UIPanGestureRecognizer) {
        resize(pan.state, by: pan.translation(in: self))
    }

    @objc private func resetTapped() { resetPlacement() }

    private func applyColors() {
        wash.fillColor = Self.washColor.resolvedColor(with: traitCollection).cgColor
        outline.strokeColor = Self.outlineColor.resolvedColor(with: traitCollection).cgColor
    }
}

/// EP214: one of the column's handles: a small blue pill with a symbol, whose touch area reaches at least 44 points
/// each way.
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
        image.frame = bounds
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let reach = RecordingColumnGuide.touchSize
        return bounds.insetBy(dx: min(0, (bounds.width - reach) / 2), dy: min(0, (bounds.height - reach) / 2)).contains(point)
    }
}
