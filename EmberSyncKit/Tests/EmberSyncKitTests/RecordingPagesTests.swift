import CoreGraphics
import Foundation
import Testing
@testable import EmberSyncKit

/// EP195: Recording Pages, a worksheet for the talk-over videos whose iPad-only guide marks the column that the
/// lesson recording shows at full size. The column's geometry maps the iPad's worksheet view onto the recorded
/// 1920 by 1080 frame exactly as the class view and the recording frame it, and the worksheet itself is a grid
/// notebook filed under Recording Pages, so it stays on the iPad. Every name, drawing and PDF is synthetic.
struct RecordingColumnTests {
    /// An iPad Air (4th generation) worksheet view in landscape: 1180 points wide, as tall as the talk-over tool's page
    /// crop implies (its left edge at x 90 is the left edge of a picture 1740 by 1080, so 1180 x 1080 / 1740).
    static let airView = CGSize(width: 1_180, height: 1_180 * 1_080 / 1_740.0)

    /// Worksheet views the column must fit for: landscape and portrait iPads with and without the header, split view,
    /// and a view wider than 16:9, which the recording fits by its width instead.
    /// The worksheet view measured on an iPad Air 11-inch (M4) simulator in landscape (1180 by 820 points), under the
    /// header and the notebook tabs, by `RecordingPagesUITests`.
    static let measuredAirView = CGSize(width: 1_180, height: 669)

    static let views: [CGSize] = [
        airView, measuredAirView, CGSize(width: 1_180, height: 820), CGSize(width: 1_194, height: 834), CGSize(width: 1_376, height: 1_032),
        CGSize(width: 1_210, height: 780), CGSize(width: 820, height: 1_180), CGSize(width: 694, height: 760),
        CGSize(width: 1_600, height: 600), CGSize(width: 1_366, height: 980)
    ]

    @Test func theRecordingFramesTheWorksheetViewByItsHeightWithNoMargin() throws {
        let picture = RecordingColumn.picture(viewSize: Self.airView)
        #expect(abs(picture.minX - 90) < 0.001 && abs(picture.maxX - 1_830) < 0.001)
        #expect(picture.minY == 0 && picture.height == 1_080)
        #expect(abs(RecordingColumn.scale(viewSize: Self.airView) - 1_080 / Self.airView.height) < 1e-9)
        // Wider than 16:9: fitted by its width and centred top to bottom.
        let wide = RecordingColumn.picture(viewSize: CGSize(width: 1_600, height: 600))
        #expect(wide.minX == 0 && wide.width == 1_920 && abs(wide.midY - 540) < 0.001)
        #expect(RecordingColumn.picture(viewSize: .zero) == .zero)
        #expect(RecordingColumn.recordedColumn(viewSize: .zero) == nil && RecordingColumn.viewColumn(viewSize: .zero) == nil)
    }

    /// On the iPad Air the column is the tool's page crop's left 1000 by 850 pixels, centred top to bottom: x 90 to
    /// 1090 and y 115 to 965 in the recording, the left 678 by 576 points of the worksheet view from 78 points down.
    @Test func onTheIPadAirTheColumnIsTheLeftOfThePageCropWithEvenTopAndBottomMargins() throws {
        let recorded = try #require(RecordingColumn.recordedColumn(viewSize: Self.airView))
        #expect(abs(recorded.minX - 90) < 0.001 && abs(recorded.width - 1_000) < 0.001)
        #expect(abs(recorded.minY - 115) < 0.001 && abs(recorded.height - 850) < 0.001)
        let view = try #require(RecordingColumn.viewColumn(viewSize: Self.airView))
        #expect(abs(view.minX) < 0.001)
        #expect(abs(view.width - 1_000 * Self.airView.height / 1_080) < 0.001)
        #expect(abs(view.width - 678.1) < 0.1 && abs(view.height - 576.4) < 0.1 && abs(view.minY - 78.0) < 0.1)
        // About two thirds of the page crop's width and four fifths of its height.
        #expect(abs(recorded.width / RecordingColumn.pageCrop.width - 0.658) < 0.001)
        #expect(abs(recorded.height / RecordingColumn.pageCrop.height - 0.787) < 0.001)
    }

    /// The measured view is taller for its width than the crop implies, so the picture runs nearly the frame's whole
    /// width (x 7.5 to 1912.5, 1.614 recorded px a point) and the column starts at the crop's left edge, 51 points into the view.
    @Test func onTheMeasuredIPadAirViewTheColumnStillSitsAtTheLeftOfThePageCrop() throws {
        let picture = RecordingColumn.picture(viewSize: Self.measuredAirView)
        #expect(abs(picture.minX - 7.53) < 0.01 && picture.height == 1_080)
        let recorded = try #require(RecordingColumn.recordedColumn(viewSize: Self.measuredAirView))
        #expect(abs(recorded.minX - 90) < 0.001 && abs(recorded.width - 1_000) < 0.001)
        #expect(abs(recorded.minY - 115) < 0.001 && abs(recorded.height - 850) < 0.001)
        let view = try #require(RecordingColumn.viewColumn(viewSize: Self.measuredAirView))
        #expect(abs(view.minX - 51.1) < 0.1 && abs(view.width - 619.4) < 0.1)
        #expect(abs(view.minY - 71.2) < 0.1 && abs(view.height - 526.5) < 0.1)
    }

    @Test func onEveryViewTheColumnFitsTheFullSizeBoxInsideThePageCropAndThePicture() throws {
        for size in Self.views {
            let recorded = try #require(RecordingColumn.recordedColumn(viewSize: size))
            let picture = RecordingColumn.picture(viewSize: size)
            let area = RecordingColumn.pageCrop.intersection(picture)
            #expect(recorded.width <= RecordingColumn.maxWidth && recorded.height <= RecordingColumn.maxHeight, "\(size)")
            #expect(area.insetBy(dx: -0.001, dy: -0.001).contains(recorded), "\(size): inside the crop and the picture")
            #expect(abs(recorded.minX - area.minX) < 0.001, "\(size): left-aligned")
            #expect(abs((recorded.minY - area.minY) - (area.maxY - recorded.maxY)) < 0.001, "\(size): even top and bottom")
            #expect(recorded.width == min(RecordingColumn.maxWidth, area.width), "\(size): as wide as it may be")
            #expect(recorded.height == min(RecordingColumn.maxHeight, area.height), "\(size): as tall as it may be")

            // The guide the iPad draws lands exactly on that column in the recording.
            let view = try #require(RecordingColumn.viewColumn(viewSize: size))
            let back = RecordingColumn.toRecorded(view, viewSize: size)
            #expect(abs(back.minX - recorded.minX) < 0.001 && abs(back.minY - recorded.minY) < 0.001, "\(size)")
            #expect(abs(back.width - recorded.width) < 0.001 && abs(back.height - recorded.height) < 0.001, "\(size)")
            #expect(CGRect(origin: .zero, size: size).insetBy(dx: -0.001, dy: -0.001).contains(view), "\(size): on screen")
        }
    }

    /// The column is fixed on the iPad's screen, and the recording shows the screen's worksheet view whatever the
    /// zoom or scroll, so writing inside it is inside the column in the recording on every page: the mapping takes the
    /// view's size only.
    @Test func aPointOnTheScreenLandsAtTheSamePlaceInTheRecordingWhereverThePageIs() throws {
        let column = try #require(RecordingColumn.viewColumn(viewSize: Self.airView))
        let recorded = try #require(RecordingColumn.recordedColumn(viewSize: Self.airView))
        // A stroke along the column's inside edges, 1 point in, lands 1.475 px in, wherever the page has scrolled.
        let stroke = column.insetBy(dx: 1, dy: 1)
        let landed = RecordingColumn.toRecorded(stroke, viewSize: Self.airView)
        #expect(recorded.contains(landed))
        #expect(abs(landed.minX - recorded.minX - RecordingColumn.scale(viewSize: Self.airView)) < 0.001)
        let back = RecordingColumn.toView(landed, viewSize: Self.airView)
        #expect(abs(back.minX - stroke.minX) < 0.001 && abs(back.maxY - stroke.maxY) < 0.001)
    }

    #if os(macOS)
    /// The frame the column is measured in is the lesson recording's.
    @Test func theRecordedFrameIsTheLessonRecordingsFrame() {
        let settings = LessonSegmentWriter.Settings()
        #expect(CGSize(width: settings.width, height: settings.height) == RecordingColumn.recordedFrame)
    }
    #endif
}

#if os(macOS)
@Suite(.serialized)
struct RecordingPagesTests {
    /// Stands in for the app's one-page A3 blank PDF (`PaperTemplateRenderer.pdfData(for: RecordingPages.template)`).
    static let blankPDF = Data("%PDF synthetic A3 blank paper".utf8)

    @Test func aNewRecordingPagesIsOneIPadOnlyPageFiledUnderRecordingPages() async throws {
        let root = temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        let pages = try await store.createRecordingPages(pdf: Self.blankPDF, now: fixtureDate)
        #expect(pages.isRecordingPages && pages.isGridNotebook)
        #expect(pages.title == "Recording Pages" && pages.subject == "Recording Pages")
        #expect(pages.role == .student && pages.status == .current && pages.source.publication == nil)
        #expect(pages.pageCount == 1 && !pages.hasInk)
        #expect(try Data(contentsOf: try await store.originalURL(documentID: pages.id)) == Self.blankPDF)
        #expect(RecordingPages.template == PaperTemplate(kind: .blank, size: .a3, orientation: .portrait, color: .white))

        let second = try await store.createRecordingPages(pdf: Self.blankPDF, now: fixtureDate)
        #expect(second.title == "Recording Pages (2)" && second.isRecordingPages)
        // A grid notebook is not one, and neither is a delivered worksheet in a Drive folder of that name.
        let grid = try await store.createGridNotebook(pdf: Self.blankPDF, now: fixtureDate)
        #expect(!grid.isRecordingPages)
        let sheet = try await store.importPDF(data: Data("synthetic sheet".utf8),
                                              source: SourcePath(classFolder: RecordingPages.subject, relativePath: "Sheet.pdf"),
                                              pageCount: 1, now: fixtureDate)
        #expect(sheet.subject == RecordingPages.subject && !sheet.isRecordingPages)

        // Its record is a grid notebook's, with no key of its own, and it is still one when the library opens again.
        let json = try String(contentsOf: root.appendingPathComponent(pages.id.uuidString + "/doc.json"), encoding: .utf8)
        #expect(json.contains("\"gridNotebook\" : true") && !json.contains("recording"))
        let reopened = try LibraryStore(root: root)
        #expect(try await reopened.document(pages.id).isRecordingPages)
        // Renamed, it stays Recording Pages.
        let renamed = try await reopened.renameGridNotebook(pages.id, to: "Kinetics take 2")
        #expect(renamed.title == "Kinetics take 2" && renamed.isRecordingPages)
    }

    @Test func theBackupNeverOffersRecordingPages() async throws {
        let harness = try BackupHarness(); defer { harness.remove() }
        let pages = try await harness.store.createRecordingPages(pdf: Self.blankPDF, now: fixtureDate)
        try await harness.store.saveDrawing(Data("synthetic recording ink".utf8), documentID: pages.id, page: 0, hasInk: true)
        #expect(await harness.queue().next() == nil)
    }
}
#endif
