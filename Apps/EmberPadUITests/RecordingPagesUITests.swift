import XCTest

/// EP195: Recording Pages is two taps from the library. New (+) › Recording Pages starts one page and opens straight
/// onto it, with the recording column marked over the worksheet: a guide covering the worksheet view under the header,
/// in landscape, as the lesson is recorded, and held upright too.
final class RecordingPagesUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// Launches a fresh library, as on a first run, with the iPad held `orientation`.
    private func launch(_ orientation: UIDeviceOrientation) {
        XCUIDevice.shared.orientation = orientation
        app = XCUIApplication()
        app.launchArguments = ["-EmberPadUITestWorksheet"]
        app.launch()
    }

    override func tearDownWithError() throws {
        XCUIDevice.shared.orientation = .portrait
    }

    func testNewRecordingPagesOpensOntoItsPageWithTheColumnMarked() throws {
        launch(.landscapeLeft)
        let (frame, window) = try openRecordingPages()
        XCTAssertGreaterThan(frame.width, frame.height, "landscape")
        XCTAssertEqual(frame.width, window.width, accuracy: 1, "the whole width of the worksheet")
        XCTAssertLessThanOrEqual(frame.maxY, window.maxY, "on the screen")
        XCTAssertGreaterThan(frame.minY, window.minY, "under the header")
    }

    /// Held upright the worksheet view is as wide as the screen and taller than it is wide, and the guide covers it.
    func testInPortraitTheColumnIsMarkedOverTheWholeWorksheetView() throws {
        launch(.portrait)
        let (frame, window) = try openRecordingPages()
        XCTAssertGreaterThan(frame.height, frame.width, "portrait")
        XCTAssertEqual(frame.width, window.width, accuracy: 1, "the whole width of the worksheet")
        XCTAssertLessThanOrEqual(frame.maxY, window.maxY, "on the screen")
        XCTAssertGreaterThan(frame.minY, window.minY, "under the header")
    }

    /// New (+) › Recording Pages, then the guide's frame (the worksheet view's) and the window's, logged for the record.
    private func openRecordingPages() throws -> (frame: CGRect, window: CGRect) {
        let newMenu = app.buttons["New"]
        XCTAssertTrue(newMenu.waitForExistence(timeout: 30), "the library toolbar has New (+)")
        newMenu.tap()
        let recordingPages = app.buttons["Recording Pages"]
        XCTAssertTrue(recordingPages.waitForExistence(timeout: 10), "New offers Recording Pages")
        recordingPages.tap()

        XCTAssertTrue(app.otherElements["Tools"].waitForExistence(timeout: 30), "it opened with its tools")
        let title = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Recording Pages")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10), "the open worksheet is called Recording Pages")
        XCTAssertTrue(((title.value as? String) ?? "").hasPrefix("Page 1 of 1"), "on its one page")

        let guide = app.otherElements["RecordingColumnGuide"]
        XCTAssertTrue(guide.waitForExistence(timeout: 10), "the recording column is marked")
        let window = app.windows.firstMatch.frame
        let frame = guide.frame
        XCTContext.runActivity(named: "worksheet view \(frame.width) x \(frame.height) at y \(frame.minY) in \(window.size)") { _ in }
        print("EP195 worksheet view \(frame.width) x \(frame.height) at y \(frame.minY) in \(window.size)")
        return (frame, window)
    }
}
