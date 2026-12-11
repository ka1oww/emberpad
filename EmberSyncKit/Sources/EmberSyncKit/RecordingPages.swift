import CoreGraphics
import Foundation

// EP195: Recording Pages. A worksheet to write on for the TikTok talk-over videos, which are cut from the Mac
// Companion's landscape lesson recording (1920 by 1080). The talk-over tool takes the page from that frame and shrinks
// it until all the ink of the whole video fits a 1080-wide portrait video, so writing kept inside a column about two
// thirds of the page wide shows at full size instead of about 0.7x. A Recording Pages worksheet shows that column on
// the iPad as a guide, and only on the iPad: the guide is a view over the worksheet, not paper or ink, so it never
// reaches the class view, Present on Mac or the recording.
//
// It is a grid notebook in every other way (EP188): started from the library's New menu, iPad only, renamed and deleted
// from its card. What makes it a Recording Pages worksheet is the subject it is filed in, which never changes.

public enum RecordingPages {
    /// The sidebar subject every Recording Pages worksheet is filed in.
    public static let subject = "Recording Pages"
    /// The name a new one takes; a second one is "Recording Pages (2)", and so on.
    public static let defaultTitle = "Recording Pages"
    /// The paper of its first page: A3 blank, portrait, white, so the recording holds nothing but the ink.
    public static let template = PaperTemplate(kind: .blank, size: .a3)
}

extension DocumentRecord {
    /// EP195: a Recording Pages worksheet, which shows the recording column on the iPad.
    public var isRecordingPages: Bool { isGridNotebook && subject == RecordingPages.subject }
}

extension PageEntry {
    /// EP196: a page the lasso's Teach (Recording) made: Recording Pages' paper with the part of the worksheet the lasso
    /// held. Its editor shows the recording column while it is the page in view, in any worksheet. Plain Teach's pages
    /// are A3 squared, so they are never one.
    public var isRecordingPage: Bool { excerpt != nil && template == RecordingPages.template }
}

/// Where writing goes so the talk-over tool shows the page at full size (EP195), in the lesson recording's pixels and
/// in the iPad's worksheet view.
///
/// The lesson recording draws the class view as Mirror Presenter Page (follow my view) frames it: the iPad's
/// worksheet view (the PDF view's bounds, in view points) aspect-fitted with no margin into the 1920 by 1080 frame. So
/// one view point is `scale(viewSize:)` recorded pixels at any zoom or scroll, and a rect fixed on the iPad's screen
/// is a rect fixed in the recording. The column is that rect: at most `maxWidth` by `maxHeight` recorded pixels,
/// left-aligned in the tool's page crop and on the paper, and centred top to bottom, so the top and bottom margins match.
public enum RecordingColumn {
    /// The lesson recording's frame (`LessonSegmentWriter.Settings`), in pixels.
    public static let recordedFrame = CGSize(width: 1_920, height: 1_080)
    /// The page the talk-over tool takes from that frame (x, y, width, height in recorded pixels; its `SRC_CROP`).
    public static let pageCrop = CGRect(x: 90, y: 0, width: 1_520, height: 1_080)
    /// The widest and tallest ink that shows at full size: the tool adds 40 px round the ink and fits it in a band
    /// 1080 wide, with the band's height kept for its captions (the HQ report, 30 Nov 2026).
    public static let maxWidth: CGFloat = 1_000
    public static let maxHeight: CGFloat = 850

    /// Where the worksheet view, `viewSize` points, lands in the recorded frame: aspect-fitted, centred, no margin.
    /// The same arithmetic as the iPad's `MirrorGeometry.aspectFit` and the Mac's `PresentGeometry.aspectFit`.
    public static func picture(viewSize: CGSize) -> CGRect {
        guard viewSize.width > 0, viewSize.height > 0 else { return .zero }
        let scale = min(recordedFrame.width / viewSize.width, recordedFrame.height / viewSize.height)
        let size = CGSize(width: viewSize.width * scale, height: viewSize.height * scale)
        return CGRect(x: (recordedFrame.width - size.width) / 2, y: (recordedFrame.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    /// Recorded pixels per view point.
    public static func scale(viewSize: CGSize) -> CGFloat {
        viewSize.width > 0 ? picture(viewSize: viewSize).width / viewSize.width : 0
    }

    /// The column in recorded pixels: inside the tool's page crop, the picture and the paper, starting at the left edge
    /// of all three, at most `maxWidth` wide and `maxHeight` tall, centred top to bottom. Nil when the view has no size.
    ///
    /// `paper` is the page's left and right edges in the worksheet view's points at the zoom the worksheet opens at
    /// (`paperEdges`): the PDF view keeps a margin of the worksheet's grey canvas beside the page, and nothing can be
    /// written there, so a column starting at the crop's edge would begin off the paper wherever the picture starts at
    /// it (an 1180 by 732 view puts the picture at x 90 and the A3 paper at x 137). Nil takes the crop and the picture only.
    ///
    /// EP214: `placement`, where the teacher has moved the column to on this iPad, puts it there instead, kept inside the
    /// same area and no larger than it would be (`placed`). Nil leaves it where it starts.
    public static func recordedColumn(viewSize: CGSize, paper: ClosedRange<CGFloat>? = nil,
                                      placement: RecordingColumnPlacement? = nil) -> CGRect? {
        guard let area = area(viewSize: viewSize, paper: paper) else { return nil }
        let width = min(maxWidth, area.width)
        let height = min(maxHeight, area.height)
        let column = CGRect(x: area.minX, y: area.midY - height / 2, width: width, height: height)
        guard let placement else { return column }
        return placed(placement, largest: column, in: area)
    }

    /// The column on the iPad, in the worksheet view's points (origin top left): what the guide marks.
    public static func viewColumn(viewSize: CGSize, paper: ClosedRange<CGFloat>? = nil,
                                  placement: RecordingColumnPlacement? = nil) -> CGRect? {
        guard let recorded = recordedColumn(viewSize: viewSize, paper: paper, placement: placement) else { return nil }
        return toView(recorded, viewSize: viewSize)
    }

    /// Where the column may be, in recorded pixels: inside the tool's page crop, the picture and the paper (see
    /// `recordedColumn`). Nil when the view has no size or they do not meet.
    public static func area(viewSize: CGSize, paper: ClosedRange<CGFloat>? = nil) -> CGRect? {
        var area = pageCrop.intersection(picture(viewSize: viewSize))
        if let paper, !area.isNull {
            let edges = toRecorded(CGRect(x: paper.lowerBound, y: 0, width: paper.upperBound - paper.lowerBound, height: 0),
                                   viewSize: viewSize)
            area = area.intersection(CGRect(x: edges.minX, y: area.minY, width: edges.width, height: area.height))
        }
        guard !area.isNull, area.width > 0, area.height > 0 else { return nil }
        return area
    }

    /// EP214: the smallest a moved column may be made, as a share of the column it starts as.
    public static let smallestPlacedScale: CGFloat = 0.3

    /// EP214: the column `placement` puts in `area`: the shape of `largest`, the column as it starts, as wide as
    /// `placement` asks but no wider than `largest` nor narrower than `smallestPlacedScale` of it, centred where it asks
    /// and then moved the least that puts it all inside `area`. The talk-over tool fits all the ink of the video, so
    /// writing anywhere in the page crop that fits in a column this size still shows at full size.
    public static func placed(_ placement: RecordingColumnPlacement, largest: CGRect, in area: CGRect) -> CGRect {
        guard largest.width > 0, largest.height > 0 else { return largest }
        let scale = min(max(placement.width / largest.width, smallestPlacedScale), 1)
        let size = CGSize(width: largest.width * scale, height: largest.height * scale)
        let x = min(max(placement.centre.x - size.width / 2, area.minX), area.maxX - size.width)
        let y = min(max(placement.centre.y - size.height / 2, area.minY), area.maxY - size.height)
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    /// EP214: the placement of a column `column` in the worksheet view's points: its centre and width in recorded pixels.
    public static func placement(ofViewColumn column: CGRect, viewSize: CGSize) -> RecordingColumnPlacement {
        let recorded = toRecorded(column, viewSize: viewSize)
        return RecordingColumnPlacement(centre: CGPoint(x: recorded.midX, y: recorded.midY), width: recorded.width)
    }

    /// A page's left and right edges in a worksheet view `viewWidth` points wide, the page `pageWidth` points wide
    /// shown at `scale` view points a page point and centred, as the PDF view lays a page out at its notes fit. Nil
    /// for no size.
    public static func paperEdges(viewWidth: CGFloat, pageWidth: CGFloat, scale: CGFloat) -> ClosedRange<CGFloat>? {
        guard viewWidth > 0, pageWidth > 0, scale > 0 else { return nil }
        let width = pageWidth * scale
        return (viewWidth - width) / 2...(viewWidth + width) / 2
    }

    /// EP196: the column `column` (the worksheet view's points) on a page `pageSize` points big, shown at `scale` view
    /// points a page point and centred in a view `viewWidth` points wide, as the PDF view lays a page out at its notes
    /// fit: in the page's own points (origin top left), from `top` down, cut to the page. Nil when none of it is on the
    /// page or nothing has a size.
    public static func pageColumn(_ column: CGRect, viewWidth: CGFloat, pageSize: CGSize, scale: CGFloat,
                                  top: CGFloat) -> CGRect? {
        guard viewWidth > 0, scale > 0, pageSize.width > 0, pageSize.height > 0 else { return nil }
        let left = (viewWidth - pageSize.width * scale) / 2
        let onPage = CGRect(x: (column.minX - left) / scale, y: top, width: column.width / scale, height: column.height / scale)
            .intersection(CGRect(origin: .zero, size: pageSize))
        guard !onPage.isNull, onPage.width > 0, onPage.height > 0 else { return nil }
        return onPage
    }

    /// A rect in the worksheet view's points, as the recording shows it, in recorded pixels.
    public static func toRecorded(_ rect: CGRect, viewSize: CGSize) -> CGRect {
        let picture = picture(viewSize: viewSize)
        let scale = scale(viewSize: viewSize)
        return CGRect(x: picture.minX + rect.minX * scale, y: picture.minY + rect.minY * scale,
                      width: rect.width * scale, height: rect.height * scale)
    }

    /// A rect in recorded pixels, in the worksheet view's points.
    public static func toView(_ rect: CGRect, viewSize: CGSize) -> CGRect {
        let picture = picture(viewSize: viewSize)
        let scale = scale(viewSize: viewSize)
        guard scale > 0 else { return .zero }
        return CGRect(x: (rect.minX - picture.minX) / scale, y: (rect.minY - picture.minY) / scale,
                      width: rect.width / scale, height: rect.height / scale)
    }
}

/// EP214: where the teacher has moved the recording column on this iPad, and how wide they have made it, in the lesson
/// recording's pixels, so it stays in the same place in the recording whatever the worksheet's zoom or scroll. Its
/// height follows its width, as the column's shape never changes.
public struct RecordingColumnPlacement: Codable, Equatable, Sendable {
    public var centre: CGPoint
    public var width: CGFloat

    public init(centre: CGPoint, width: CGFloat) {
        self.centre = centre
        self.width = width
    }
}
