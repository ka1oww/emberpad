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

    /// The same held upright (820 by 1180 points), measured by `RecordingPagesUITests`.
    static let measuredPortraitAirView = CGSize(width: 820, height: 1_029)

    static let views: [CGSize] = [
        airView, measuredAirView, measuredPortraitAirView, CGSize(width: 1_180, height: 820), CGSize(width: 1_194, height: 834), CGSize(width: 1_376, height: 1_032),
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

            // With the A3 paper, it is on the paper too, still as wide and as tall as it may be.
            let paper = try #require(Self.paper(pageWidth: Self.a3Width, in: size))
            let onPaper = try #require(RecordingColumn.recordedColumn(viewSize: size, paper: paper))
            let paperArea = area.intersection(RecordingColumn.toRecorded(
                CGRect(x: paper.lowerBound, y: 0, width: paper.upperBound - paper.lowerBound, height: size.height), viewSize: size))
            #expect(paperArea.insetBy(dx: -0.001, dy: -0.001).contains(onPaper), "\(size): on the paper")
            #expect(abs(onPaper.minX - paperArea.minX) < 0.001, "\(size): at the paper's or the crop's left edge")
            #expect(abs((onPaper.minY - paperArea.minY) - (paperArea.maxY - onPaper.maxY)) < 0.001, "\(size): even top and bottom")
            #expect(onPaper.width == min(RecordingColumn.maxWidth, paperArea.width), "\(size)")
        }
    }

    /// A page's paper at the worksheet's notes fit, as the PDF view lays it out: the page fitted to the view's width with
    /// the view's 24-point page margins either side (`pageBreakMargins`), and centred.
    static func paper(pageWidth: CGFloat, in size: CGSize) -> ClosedRange<CGFloat>? {
        RecordingColumn.paperEdges(viewWidth: size.width, pageWidth: pageWidth, scale: size.width / (pageWidth + 48))
    }

    static let a3Width: CGFloat = 842
    static let a4Width: CGFloat = 595.28

    /// Where the picture starts at the crop's edge (x 90), the PDF view's margin of grey canvas lies inside the crop, so
    /// the column starts at the paper's edge instead: nothing can be written on the canvas.
    @Test func theColumnStartsOnThePaperWhereTheCanvasBesideItIsInsideTheCrop() throws {
        let paper = try #require(Self.paper(pageWidth: Self.a3Width, in: Self.airView))
        #expect(abs(paper.lowerBound - 31.82) < 0.01 && abs(paper.upperBound - (1_180 - 31.82)) < 0.01)
        let recorded = try #require(RecordingColumn.recordedColumn(viewSize: Self.airView, paper: paper))
        #expect(abs(recorded.minX - 136.9) < 0.1 && abs(recorded.width - 1_000) < 0.001)
        #expect(abs(recorded.minY - 115) < 0.001 && abs(recorded.height - 850) < 0.001)
        let onPaper = RecordingColumn.toRecorded(CGRect(x: paper.lowerBound, y: 0, width: paper.upperBound - paper.lowerBound,
                                                        height: Self.airView.height), viewSize: Self.airView)
        #expect(abs(recorded.minX - onPaper.minX) < 0.001, "at the paper's left edge")
        // Without the paper it would start 47 px left of it, on the canvas.
        let atTheCrop = try #require(RecordingColumn.recordedColumn(viewSize: Self.airView))
        #expect(abs(atTheCrop.minX - 90) < 0.001 && onPaper.minX - atTheCrop.minX > 46)
        let view = try #require(RecordingColumn.viewColumn(viewSize: Self.airView, paper: paper))
        #expect(abs(view.minX - paper.lowerBound) < 0.001)

        // On the measured view the paper starts left of the crop, so the column stays at the crop's edge.
        let measuredPaper = try #require(Self.paper(pageWidth: Self.a3Width, in: Self.measuredAirView))
        let measured = try #require(RecordingColumn.recordedColumn(viewSize: Self.measuredAirView, paper: measuredPaper))
        #expect(abs(measured.minX - 90) < 0.001 && abs(measured.width - 1_000) < 0.001)
        #expect(abs(measured.minY - 115) < 0.001 && abs(measured.height - 850) < 0.001)
    }

    /// EP196: Teach (Recording) puts its question in the column on the new page. On the measured iPad Air view in
    /// landscape, in a Recording Pages worksheet (A3 notes), the column is 14.5 to 481.7 page points across, which the
    /// recording shows at x 90 to 1090; in an A4 worksheet the A3 page shows at the A4 notes' fit, overflowing the view,
    /// so the same column is narrower in the A3 page's points and further in.
    @Test func theColumnOnANewA3PageAtTheNotesFit() throws {
        let a3 = CGSize(width: Self.a3Width, height: 1_191)
        let size = Self.measuredAirView
        let fit = size.width / (Self.a3Width + 48)
        let paper = try #require(Self.paper(pageWidth: Self.a3Width, in: size))
        let column = try #require(RecordingColumn.viewColumn(viewSize: size, paper: paper))
        let onPage = try #require(RecordingColumn.pageColumn(column, viewWidth: size.width, pageSize: a3, scale: fit, top: 28.57))
        #expect(abs(onPage.minX - 14.53) < 0.01 && abs(onPage.width - 467.21) < 0.01, "\(onPage)")
        #expect(abs(onPage.minY - 28.57) < 0.001 && abs(onPage.height - 526.5 / fit) < 0.1)
        // Back on the screen and into the recording: the page's left edge is centred at the fit.
        let left = (size.width - Self.a3Width * fit) / 2
        let inView = CGRect(x: left + onPage.minX * fit, y: column.minY, width: onPage.width * fit, height: column.height)
        let recorded = RecordingColumn.toRecorded(inView, viewSize: size)
        #expect(abs(recorded.minX - 90) < 0.01 && abs(recorded.maxX - 1_090) < 0.01 && abs(recorded.minY - 115) < 0.01)

        // An A4 worksheet: the A3 page shows at the A4 notes' fit, wider than the view.
        let a4Fit = size.width / (Self.a4Width + 48)
        let a4Paper = try #require(Self.paper(pageWidth: Self.a4Width, in: size))
        let a4Column = try #require(RecordingColumn.viewColumn(viewSize: size, paper: a4Paper))
        let inA4 = try #require(RecordingColumn.pageColumn(a4Column, viewWidth: size.width, pageSize: a3, scale: a4Fit, top: 28.57))
        #expect(abs(inA4.width - a4Column.width / a4Fit) < 0.001)
        #expect(abs((size.width - Self.a3Width * a4Fit) / 2 + inA4.minX * a4Fit - a4Column.minX) < 0.001)
        #expect(inA4.minX > onPage.minX && inA4.width < onPage.width)

        // Cut to the page, and nil when none of it is on the page or nothing has a size.
        let wide = try #require(RecordingColumn.pageColumn(CGRect(x: -500, y: 0, width: 2_000, height: 400), viewWidth: size.width,
                                                           pageSize: a3, scale: fit, top: 10))
        #expect(wide.minX == 0 && abs(wide.maxX - Self.a3Width) < 0.001)
        #expect(RecordingColumn.pageColumn(CGRect(x: 2_000, y: 0, width: 100, height: 100), viewWidth: size.width, pageSize: a3,
                                           scale: fit, top: 10) == nil)
        #expect(RecordingColumn.pageColumn(column, viewWidth: 0, pageSize: a3, scale: fit, top: 10) == nil)
        #expect(RecordingColumn.pageColumn(column, viewWidth: size.width, pageSize: a3, scale: 0, top: 10) == nil)
    }

    /// EP196: a Teach (Recording) page is an added page with a question on Recording Pages' paper; plain Teach's A3
    /// squared page, plain added paper and the PDF's own pages are not.
    @Test func aRecordingPageIsAQuestionOnRecordingPagesPaper() {
        let excerpt = PageExcerpt(pdfPage: 0, rotation: 0, clips: [[.zero, CGPoint(x: 10, y: 0), CGPoint(x: 10, y: 10)]],
                                  transform: .identity)
        let recording = PageEntry(id: "r", pdfPage: nil, template: RecordingPages.template, hasInk: false, excerpt: excerpt)
        #expect(recording.isRecordingPage)
        #expect(!PageEntry(id: "t", pdfPage: nil, template: .a3Squared, hasInk: false, excerpt: excerpt).isRecordingPage)
        #expect(!PageEntry.template(RecordingPages.template).isRecordingPage)
        #expect(!PageEntry.pdf(0).isRecordingPage)
    }

    /// The recorded paper, x from its left to its right edge, of a Recording Pages page (A3) and of an ordinary A4
    /// worksheet at their notes fit, on both iPad Air views: what the lesson recording holds of the page.
    @Test func theRecordedPaperOfRecordingPagesAndOfAnA4Worksheet() throws {
        func recordedPaper(_ width: CGFloat, _ size: CGSize) throws -> CGRect {
            let paper = try #require(Self.paper(pageWidth: width, in: size))
            return RecordingColumn.toRecorded(CGRect(x: paper.lowerBound, y: 0, width: paper.upperBound - paper.lowerBound,
                                                     height: size.height), viewSize: size)
        }
        let a3 = try recordedPaper(Self.a3Width, Self.airView), a4 = try recordedPaper(Self.a4Width, Self.airView)
        #expect(abs(a3.minX - 136.9) < 0.1 && abs(a3.maxX - 1_783.1) < 0.1)
        #expect(abs(a4.minX - 154.9) < 0.1 && abs(a4.maxX - 1_765.1) < 0.1)
        let a3m = try recordedPaper(Self.a3Width, Self.measuredAirView), a4m = try recordedPaper(Self.a4Width, Self.measuredAirView)
        #expect(abs(a3m.minX - 58.9) < 0.1 && abs(a3m.maxX - 1_861.1) < 0.1)
        #expect(abs(a4m.minX - 78.6) < 0.1 && abs(a4m.maxX - 1_841.4) < 0.1)
        // Held upright the picture is narrower than the crop (x 529.7 to 1390.3, 1.050 px a point), so the paper bounds
        // the column on both sides: the A3 paper is x 552.9 to 1367.1 and the column all of it, 814 by 850 pixels.
        let upright = Self.measuredPortraitAirView
        let a3p = try recordedPaper(Self.a3Width, upright), a4p = try recordedPaper(Self.a4Width, upright)
        #expect(abs(a3p.minX - 552.9) < 0.1 && abs(a3p.maxX - 1_367.1) < 0.1)
        #expect(abs(a4p.minX - 561.8) < 0.1 && abs(a4p.maxX - 1_358.2) < 0.1)
        let uprightColumn = try #require(RecordingColumn.recordedColumn(viewSize: upright, paper: Self.paper(pageWidth: Self.a3Width, in: upright)))
        #expect(abs(uprightColumn.minX - 552.9) < 0.1 && abs(uprightColumn.width - 814.2) < 0.1)
        #expect(abs(uprightColumn.minY - 115) < 0.001 && abs(uprightColumn.height - 850) < 0.001)
        // Every page the column could be on holds it: on every view, for A3 and the narrower A4.
        for size in [Self.airView, Self.measuredAirView, upright] {
            for width in [Self.a3Width, Self.a4Width] {
                let paper = try #require(Self.paper(pageWidth: width, in: size))
                let column = try #require(RecordingColumn.recordedColumn(viewSize: size, paper: paper))
                let onPaper = try recordedPaper(width, size)
                #expect(column.minX >= onPaper.minX - 0.001 && column.maxX <= onPaper.maxX + 0.001, "\(size), \(width)")
                #expect(column.minX >= RecordingColumn.pageCrop.minX && column.maxX <= RecordingColumn.pageCrop.maxX)
            }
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

/// EP214: the teacher moves the column on the iPad, so the writing goes where the box is instead of the page being
/// zoomed and scrolled into a box that never moves. The lesson recording frames the whole worksheet view and the
/// talk-over tool fits all the ink, so the column can sit anywhere in the tool's page crop and on the paper: a moved
/// column still shows its writing at full size. It only moves: it is always the size it starts as.
struct RecordingColumnPlacementTests {
    static let size = RecordingColumnTests.measuredAirView
    static let paper = RecordingColumnTests.paper(pageWidth: RecordingColumnTests.a3Width, in: size)

    @Test func noPlacementIsTheColumnAsItWas() throws {
        for size in RecordingColumnTests.views {
            #expect(RecordingColumn.recordedColumn(viewSize: size, placement: nil) == RecordingColumn.recordedColumn(viewSize: size))
        }
    }

    @Test func aMovedColumnIsWhereItWasPutAtItsOwnSize() throws {
        let start = try #require(RecordingColumn.recordedColumn(viewSize: Self.size, paper: Self.paper))
        let placement = RecordingColumnPlacement(centre: CGPoint(x: 1_000, y: 500))
        let moved = try #require(RecordingColumn.recordedColumn(viewSize: Self.size, paper: Self.paper, placement: placement))
        #expect(abs(moved.midX - 1_000) < 0.001 && abs(moved.midY - 500) < 0.001)
        #expect(moved.size == start.size, "the TikTok outline's own size")
        // Its view column is the same rect on the screen, and a placement read back from it is the same placement.
        let view = try #require(RecordingColumn.viewColumn(viewSize: Self.size, paper: Self.paper, placement: placement))
        let back = RecordingColumn.placement(ofViewColumn: view, viewSize: Self.size)
        #expect(abs(back.centre.x - 1_000) < 0.001 && abs(back.centre.y - 500) < 0.001)
    }

    @Test func itStaysInsideThePageCropThePictureAndThePaperAtItsOwnSize() throws {
        for size in RecordingColumnTests.views {
            let paper = RecordingColumnTests.paper(pageWidth: RecordingColumnTests.a3Width, in: size)
            let start = try #require(RecordingColumn.recordedColumn(viewSize: size, paper: paper))
            let area = try #require(RecordingColumn.area(viewSize: size, paper: paper))
            for centre in [CGPoint(x: -5_000, y: -5_000), CGPoint(x: 5_000, y: 5_000), CGPoint(x: 960, y: 540)] {
                let placed = try #require(RecordingColumn.recordedColumn(viewSize: size, paper: paper,
                                                                         placement: RecordingColumnPlacement(centre: centre)))
                #expect(area.insetBy(dx: -0.001, dy: -0.001).contains(placed), "\(size) \(centre)")
                #expect(abs(placed.width - start.width) < 0.001 && abs(placed.height - start.height) < 0.001, "\(size): its own size")
            }
        }
    }

    @Test func aPlacementIsKeptAsDataAndASizeKeptByAnEarlierBuildIsReadPast() throws {
        let placement = RecordingColumnPlacement(centre: CGPoint(x: 812.5, y: 401))
        let data = try JSONEncoder().encode(placement)
        #expect(try JSONDecoder().decode(RecordingColumnPlacement.self, from: data) == placement)
        // The build installed before the box only moved kept a width too: its place is kept and its size is not.
        let earlier = Data(#"{"centre":[812.5,401],"width":300}"#.utf8)
        let read = try JSONDecoder().decode(RecordingColumnPlacement.self, from: earlier)
        #expect(read == placement)
        let start = try #require(RecordingColumn.recordedColumn(viewSize: Self.size, paper: Self.paper))
        let placed = try #require(RecordingColumn.recordedColumn(viewSize: Self.size, paper: Self.paper, placement: read))
        #expect(placed.size == start.size, "an old size never makes the box smaller")
    }
}
