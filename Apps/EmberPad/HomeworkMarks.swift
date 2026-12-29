import EmberSyncKit
import Observation
import PDFKit
import SwiftUI
import UIKit

// EP248: the homework marks. The Mac says which questions of a worksheet are homework for a lesson and where their
// printed labels are (`HomeworkInstruction`); here each label gets a small baby pink box behind it. A mark is a layer
// between the page and its ink: never ink, never in the PDF, so the eraser, the lasso, undo, exports, saved ink and the
// ink backup know nothing of it. The class sees it, on the projector and in the page Present on Mac sends.

/// Which marks each open worksheet shows. It keeps what the Mac sent, picks the lesson, and gives every open session its
/// marks, page by page (`DocumentSession.homeworkMarks`), which is the only place anything that draws reads them from. So
/// the page, the projector and the page copy for the Mac change together.
@MainActor
@Observable
final class HomeworkMarks {
    static let hiddenKey = "homeworkMarks.hidden.v1"

    /// More's "Hide homework marks", for every worksheet on this iPad, until it is switched off.
    var isHidden: Bool {
        didSet {
            guard isHidden != oldValue else { return }
            defaults.set(isHidden, forKey: Self.hiddenKey)
            refresh()
        }
    }

    /// The open sessions, set by the library that holds them.
    @ObservationIgnored var sessions: () -> [DocumentSession] = { [] }

    @ObservationIgnored private var kept: KeptHomework
    /// EP249: what the Mac listed in this launch's last sync. Only those may clear ink: a file that has gone since is kept
    /// for its marks, and may have been taken back.
    @ObservationIgnored private var listed: [HomeworkInstruction] = []
    /// The boxes made for each worksheet's latest instruction, by its bytes and in the PDF's own pages, so that turning a
    /// page or opening the worksheet again draws nothing over.
    @ObservationIgnored private var made: [ContentHash: (marks: [HomeworkMark], boxes: [Int: [CGRect]])] = [:]
    @ObservationIgnored private let file: KeptHomeworkFile?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored let now: () -> Date
    @ObservationIgnored private var lessonEnd: Task<Void, Never>?
    @ObservationIgnored private var unsaved = false

    /// `url` nil keeps nothing past this launch.
    init(url: URL? = nil, defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        file = url.map(KeptHomeworkFile.init)
        self.defaults = defaults
        self.now = now
        kept = file?.read() ?? KeptHomework()
        isHidden = defaults.bool(forKey: Self.hiddenKey)
        waitForLessonEnd()
    }

    /// The Mac's list came with a sync. No list, or one without a worksheet, takes nothing away.
    func take(_ list: [HomeworkInstruction]?) {
        let before = kept
        listed = list ?? []
        if let list { kept.take(list, now: now()) }
        if kept != before || unsaved, let file {
            // One that cannot be written now is shown all the same, and written with the next sync.
            do { try file.write(kept); unsaved = false } catch { unsaved = true }
        }
        if kept != before { refresh() }
    }

    /// Gives every open worksheet the marks it should show now: after the Mac's list changed, a lesson ended, the switch
    /// was used, or the app came back.
    func refresh() {
        for session in sessions() { Task { await mark(session) } }
        waitForLessonEnd()
    }

    /// Gives `session` its marks. With none for exactly this worksheet, it does nothing more than look.
    func mark(_ session: DocumentSession) async {
        // Looked up again after the boxes were made: the list, the lesson or the switch may have changed meanwhile.
        while let marks = marks(for: session.record) {
            let hash = session.record.source.sha256
            if let made = made[hash], made.marks == marks {
                return session.show(homeworkMarks: HomeworkMarkPlaces.shown(made.boxes, in: session))
            }
            let job = HomeworkMarkPlaces.Job(marks: marks, session: session)
            made[hash] = (marks, await Task.detached(priority: .userInitiated) { job.boxes() }.value)
        }
        session.show(homeworkMarks: [:])
    }

    /// EP249: the instruction that wants `record`'s old ink gone now, if any: the one whose marks the worksheet shows, or
    /// would without the switch, while the Mac still lists it.
    func instructionToClear(_ record: DocumentRecord) -> HomeworkInstruction? {
        let now = now()
        guard let paper = record.paperKey, let own = kept.instruction(paperKey: paper, sha256: record.source.sha256, now: now),
              listed.contains(own), own.mayClearInk(of: record, at: now) else { return nil }
        return own
    }

    /// Only ever for a Student copy the Mac prepared, by its paper and its exact bytes.
    private func marks(for record: DocumentRecord) -> [HomeworkMark]? {
        guard !isHidden, record.role == .student, let paper = record.paperKey else { return nil }
        return kept.instruction(paperKey: paper, sha256: record.source.sha256, now: now())?.marks
    }

    /// Looks again when the next lesson ends, for a worksheet that stays open past it.
    private func waitForLessonEnd() {
        lessonEnd?.cancel()
        lessonEnd = nil
        let now = now()
        guard let end = kept.nextChange(after: now) else { return }
        lessonEnd = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(end.timeIntervalSince(now))) } catch { return }
            self?.refresh()
        }
    }
}

/// Where the marks go.
enum HomeworkMarkPlaces {
    /// Room round a label, where the page is empty. The box the Mac sends is as tall as the line of text.
    static let room = CGSize(width: 5, height: 2)
    /// The least that stays free between a mark and other print, or another mark.
    static let clearance: CGFloat = 1

    /// The label boxes of `marks` on the PDF's own pages, worked out off the main thread from copies of those pages.
    struct Job: @unchecked Sendable {
        fileprivate let pages: [Int: (page: PDFPage, labels: [CGRect])]

        @MainActor
        init(marks: [HomeworkMark], session: DocumentSession) {
            var labels: [Int: [CGRect]] = [:]
            for mark in marks {
                guard let label = mark.label else { continue }
                labels[mark.page, default: []].append(CGRect(x: label.left, y: label.top, width: label.right - label.left,
                                                             height: label.bottom - label.top))
            }
            var pages: [Int: (PDFPage, [CGRect])] = [:]
            for (index, entry) in session.pages.pages.enumerated() where entry.isOriginal {
                guard let own = entry.pdfPage, let boxes = labels[own], let page = session.pdf.page(at: index)?.copy() as? PDFPage else { continue }
                // As the PDF has it, without the teacher's turns.
                page.rotation = (page.rotation - entry.rotation + 360) % 360
                pages[own] = (page, boxes)
            }
            self.pages = pages
        }

        func boxes() -> [Int: [CGRect]] {
            pages.compactMapValues { page, labels in
                let boxes = HomeworkMarkPlaces.boxes(for: labels, on: page)
                return boxes.isEmpty ? nil : boxes
            }
        }
    }

    /// `boxes`, on the PDF's own pages, as they lie on `session`'s pages, by page index. A page the teacher added, a
    /// duplicate or a Teach page gets none; a moved page takes its own along; a turned one turns them as it turns its ink.
    @MainActor
    static func shown(_ boxes: [Int: [CGRect]], in session: DocumentSession) -> [Int: [CGRect]] {
        var shown: [Int: [CGRect]] = [:]
        for (index, entry) in session.pages.pages.enumerated() where entry.isOriginal {
            guard let own = entry.pdfPage, let boxes = boxes[own], let page = session.pdf.page(at: index) else { continue }
            let unturned = PageInkRotation.unturnedSize(displayed: page.displayedSize, quarterTurns: entry.quarterTurns)
            let turn = PageInkRotation.transform(quarterTurns: entry.quarterTurns, unturned: unturned)
            shown[index] = boxes.map { $0.applying(turn) }
        }
        return shown
    }

    /// The mark for each label on `page`: the label's box with a little room round it, as far as the page is empty there,
    /// so a mark never reaches the next label however close it is printed. A label that is not wholly on the page as it
    /// shows gets none, and none does on a page whose measures are not plain points.
    static func boxes(for labels: [CGRect], on page: PDFPage) -> [CGRect] {
        let size = page.displayedSize
        let whole = CGRect(origin: .zero, size: size)
        let crop = page.bounds(for: .cropBox), media = page.bounds(for: .mediaBox)
        guard page.rotation % 90 == 0, media.insetBy(dx: -0.5, dy: -0.5).contains(crop), hasPlainPoints(page) else { return [] }
        let labels = labels.filter { whole.insetBy(dx: -0.5, dy: -0.5).contains($0) }
        guard !labels.isEmpty, let print = PagePrint(page, size: size) else { return [] }
        var boxes = labels.map { print.room(round: $0).intersection(whole) }
        // Two marks side by side, or one above the other, keep apart too.
        for one in boxes.indices {
            for other in boxes.indices where other != one {
                let gap = labels[other].minX - labels[one].maxX, below = labels[other].minY - labels[one].maxY
                guard boxes[one].insetBy(dx: -clearance / 2, dy: -clearance / 2).intersects(boxes[other].insetBy(dx: -clearance / 2, dy: -clearance / 2))
                else { continue }
                if gap >= 0 {
                    let middle = labels[one].maxX + gap / 2, half = min(clearance, gap) / 2
                    boxes[one].size.width = min(boxes[one].maxX, middle - half) - boxes[one].minX
                    boxes[other] = boxes[other].cut(left: middle + half)
                } else if below >= 0 {
                    let middle = labels[one].maxY + below / 2, half = min(clearance, below) / 2
                    boxes[one].size.height = min(boxes[one].maxY, middle - half) - boxes[one].minY
                    boxes[other] = boxes[other].cut(top: middle + half)
                }
            }
        }
        return boxes
    }

    /// A PDF page can say its unit is not 1/72 inch, and then the Mac's numbers and PDFKit's are not the same.
    private static func hasPlainPoints(_ page: PDFPage) -> Bool {
        var unit: CGPDFReal = 1
        guard let dictionary = page.pageRef?.dictionary, CGPDFDictionaryGetNumber(dictionary, "UserUnit", &unit) else { return true }
        return unit == 1
    }
}

private extension CGRect {
    func cut(left: CGFloat) -> CGRect { left <= minX ? self : CGRect(x: left, y: minY, width: maxX - left, height: height) }
    func cut(top: CGFloat) -> CGRect { top <= minY ? self : CGRect(x: minX, y: top, width: width, height: maxY - top) }
}

/// Where one page has print, from a small grey picture of it.
private struct PagePrint {
    private let pixels: [UInt8]
    private let width: Int, height: Int
    private let scale: CGFloat

    /// Three pixels a point: half a point of a thin letter still shows.
    init?(_ page: PDFPage, size: CGSize) {
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(3, 3_600 / max(size.width, size.height))
        let width = Int((size.width * scale).rounded(.up)), height = Int((size.height * scale).rounded(.up))
        var pixels = [UInt8](repeating: 255, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            // The bitmap's first row is the page's top, and the page is drawn upright in it.
            context.translateBy(x: 0, y: CGFloat(height) - size.height * scale)
            context.scaleBy(x: scale, y: scale)
            page.draw(with: .cropBox, to: context)
            return true
        }
        guard drawn else { return nil }
        self.pixels = pixels
        self.scale = scale
        self.width = width
        self.height = height
    }

    /// `label` with `HomeworkMarkPlaces.room` on each side, less where print is nearer than that.
    func room(round label: CGRect) -> CGRect {
        let room = HomeworkMarkPlaces.room
        let above = free(from: label.minY, step: -1, most: room.height, across: label.minX...label.maxX, vertical: true)
        let below = free(from: label.maxY, step: 1, most: room.height, across: label.minX...label.maxX, vertical: true)
        let rows = (label.minY - above)...(label.maxY + below)
        let left = free(from: label.minX, step: -1, most: room.width, across: rows, vertical: false)
        let right = free(from: label.maxX, step: 1, most: room.width, across: rows, vertical: false)
        return CGRect(x: label.minX - left, y: label.minY - above, width: label.width + left + right, height: label.height + above + below)
    }

    /// How far from `edge` the page is empty, up to `most`, keeping the clearance from what comes next. The first two
    /// thirds of a point do not count: the label's own letters may reach that far out of its box.
    private func free(from edge: CGFloat, step: CGFloat, most: CGFloat, across: ClosedRange<CGFloat>, vertical: Bool) -> CGFloat {
        let own: CGFloat = 2 / 3
        var distance = own
        while distance < most + HomeworkMarkPlaces.clearance {
            if hasPrint(at: edge + step * distance, across: across, vertical: vertical) {
                return min(max(distance - HomeworkMarkPlaces.clearance, 0), most)
            }
            distance += 1 / scale
        }
        return most
    }

    private func hasPrint(at position: CGFloat, across: ClosedRange<CGFloat>, vertical: Bool) -> Bool {
        let line = Int(position * scale), limit = vertical ? height : width, end = vertical ? width : height
        guard position >= 0, line < limit else { return false }
        let from = max(Int(across.lowerBound * scale), 0), to = min(Int(across.upperBound * scale), end - 1)
        guard from <= to else { return false }
        return (from...to).contains { pixels[vertical ? line * width + $0 : $0 * width + line] < 200 }
    }
}

/// What a mark looks like, wherever it is drawn: a rounded baby pink box, multiplied into the page so the black print on
/// it stays black, as a highlight in a book would.
enum HomeworkMarkStyle {
    static let color = UIColor(red: 0xFF / 255, green: 0xCD / 255, blue: 0xDC / 255, alpha: 1)
    static let cornerRadius: CGFloat = 3

    static func path(_ boxes: [CGRect]) -> CGPath {
        let path = CGMutablePath()
        for box in boxes {
            let radius = min(cornerRadius, box.width / 2, box.height / 2)
            path.addRoundedRect(in: box, cornerWidth: radius, cornerHeight: radius)
        }
        return path
    }

    /// Draws `boxes` over a page already in `context`, whose origin is the page's top left.
    static func draw(_ boxes: [CGRect], in context: CGContext) {
        guard !boxes.isEmpty else { return }
        context.saveGState()
        context.setBlendMode(.multiply)
        context.setFillColor(color.cgColor)
        context.addPath(path(boxes))
        context.fillPath()
        context.restoreGState()
    }

    static func makeLayer() -> CAShapeLayer {
        let layer = CAShapeLayer()
        style(layer)
        return layer
    }

    static func style(_ layer: CAShapeLayer) {
        layer.fillColor = color.cgColor
        layer.compositingFilter = PageInkView.multiplyFilter
    }
}

/// One page's marks on the iPad, on PDFKit's page view under the ink's overlay (`PageOverlayView.homeworkMarks`), in the
/// page's displayed space. It takes no touches.
final class HomeworkMarksView: UIView {
    override class var layerClass: AnyClass { CAShapeLayer.self }

    var boxes: [CGRect] = [] {
        didSet { if boxes != oldValue { (layer as? CAShapeLayer)?.path = HomeworkMarkStyle.path(boxes) } }
    }

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        isOpaque = false
        if let layer = layer as? CAShapeLayer { HomeworkMarkStyle.style(layer) }
    }

    required init?(coder: NSCoder) { nil }
}

/// More's switch, beside the page's other view switches.
struct HomeworkMarksRow: View {
    static let title = "Hide homework marks"
    static let identifier = "HideHomeworkMarksToggle"
    @Bindable var marks: HomeworkMarks

    var body: some View {
        Section {
            Toggle(isOn: $marks.isHidden) { Label(Self.title, systemImage: "eye.slash") }
                .accessibilityIdentifier(Self.identifier)
        }
    }
}
