import XCTest

/// EP209: More (the three dots at the top right) › TikTok outline marks the recording column over an ordinary worksheet,
/// the same guide Recording Pages shows, and takes it away again; it stays on across a relaunch until switched off.
final class RecordingOutlineUITests: XCTestCase {
    private var app: XCUIApplication!
    private var guide: XCUIElement { app.otherElements["RecordingColumnGuide"] }

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        app = XCUIApplication()
        app.launchArguments = ["-EmberPadUITestWorksheet"]
        app.launch()
    }

    override func tearDownWithError() throws { XCUIDevice.shared.orientation = .portrait }

    func testMoreTikTokOutlineShowsAndHidesTheColumnAndIsKeptAcrossALaunch() {
        openWorksheet()
        XCTAssertFalse(guide.exists, "an ordinary worksheet shows no column at first")

        setOutline()
        XCTAssertTrue(guide.waitForExistence(timeout: 10), "switched on, the column is marked")
        let window = app.windows.firstMatch.frame
        XCTAssertEqual(guide.frame.width, window.width, accuracy: 1, "over the whole worksheet view")
        XCTAssertGreaterThan(guide.frame.minY, window.minY, "under the header")
        screenshot("TikTok outline on an ordinary worksheet")

        // The tools stay as they were.
        XCTAssertTrue(app.otherElements["Tools"].exists)

        // A later launch keeps it on.
        app.terminate()
        app.launchArguments = ["-EmberPadUITestWorksheet", "-EmberPadUITestKeepLibrary"]
        app.launch()
        // The worksheet left open comes back by itself; otherwise it is opened from the library.
        if !app.otherElements["Tools"].waitForExistence(timeout: 15) { openWorksheet() }
        XCTAssertTrue(guide.waitForExistence(timeout: 10), "still on after a relaunch")

        setOutline()
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: guide)
        waitForExpectations(timeout: 10)
        screenshot("TikTok outline off")
    }

    /// EP214: a finger drags the box by its grip and sizes it by its corner, instead of the page being zoomed and
    /// scrolled into it; it stays where it was left across a relaunch, and a double tap on the grip puts it back.
    func testTheBoxIsMovedAndSizedByAFingerAndKeptAcrossALaunch() {
        openWorksheet()
        setOutline()
        XCTAssertTrue(guide.waitForExistence(timeout: 10))
        let grip = app.descendants(matching: .any)["RecordingColumnGuide.Move"].firstMatch
        let corner = app.descendants(matching: .any)["RecordingColumnGuide.Resize"].firstMatch
        XCTAssertTrue(grip.waitForExistence(timeout: 10), "the box has a grip")
        XCTAssertTrue(corner.exists, "and a corner")
        let startGrip = grip.frame, startCorner = corner.frame

        // Made smaller by its corner: the corner comes in, the grip (the top edge's middle) with it.
        drag(corner, by: CGVector(dx: -150, dy: -150))
        let smallerCorner = corner.frame
        XCTAssertLessThan(smallerCorner.midX, startCorner.midX - 60, "smaller")
        XCTAssertLessThan(smallerCorner.midY, startCorner.midY - 60)
        XCTAssertLessThan(grip.frame.midX, startGrip.midX - 30, "from the same top left")

        // Moved by its grip, right and up.
        let before = grip.frame
        drag(grip, by: CGVector(dx: 160, dy: -30))
        XCTAssertEqual(grip.frame.midX, before.midX + 160, accuracy: 4, "moved right")
        XCTAssertEqual(grip.frame.midY, before.midY - 30, accuracy: 4, "and up")
        XCTAssertEqual(corner.frame.midX, smallerCorner.midX + 160, accuracy: 4, "the whole box with it")
        XCTAssertTrue(app.otherElements["Tools"].exists, "the worksheet is still open")
        screenshot("TikTok outline moved and made smaller")
        let moved = grip.frame

        // A later launch finds it where it was left.
        app.terminate()
        app.launchArguments = ["-EmberPadUITestWorksheet", "-EmberPadUITestKeepLibrary"]
        app.launch()
        if !app.otherElements["Tools"].waitForExistence(timeout: 15) { openWorksheet() }
        XCTAssertTrue(grip.waitForExistence(timeout: 10))
        XCTAssertEqual(grip.frame.midX, moved.midX, accuracy: 2, "still where it was left after a relaunch")
        XCTAssertEqual(grip.frame.midY, moved.midY, accuracy: 2)

        // A double tap on the grip puts it back.
        grip.doubleTap()
        let back = NSPredicate { _, _ in abs(grip.frame.midX - startGrip.midX) < 2 && abs(grip.frame.midY - startGrip.midY) < 2 }
        expectation(for: back, evaluatedWith: nil)
        waitForExpectations(timeout: 10)
        XCTAssertEqual(corner.frame.midX, startCorner.midX, accuracy: 2, "at its first size")
    }

    /// A finger presses on `element` and drags it by `offset` points.
    private func drag(_ element: XCUIElement, by offset: CGVector) {
        let start = element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.2, thenDragTo: start.withOffset(offset), withVelocity: .slow, thenHoldForDuration: 0.2)
    }

    /// Opens More and taps TikTok outline, which switches it.
    private func setOutline() {
        let more = app.buttons["More options"]
        XCTAssertTrue(more.waitForExistence(timeout: 10))
        more.tap()
        let row = app.collectionViews.descendants(matching: .any)["TikTokOutlineToggle"].firstMatch
        let fallback = app.buttons["TikTok outline"].firstMatch
        let item = row.waitForExistence(timeout: 5) ? row : fallback
        XCTAssertTrue(item.waitForExistence(timeout: 10), "More offers TikTok outline")
        item.tap()
    }

    private func openWorksheet() {
        let folder = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "UI Test, folder")).firstMatch
        let card = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Toolbar Drag")).firstMatch
        for _ in 0..<3 where !card.exists {
            if folder.waitForExistence(timeout: 5) { folder.tap() }
            if card.waitForExistence(timeout: 10) { break }
        }
        XCTAssertTrue(card.waitForExistence(timeout: 15))
        card.tap()
        XCTAssertTrue(app.otherElements["Tools"].waitForExistence(timeout: 30))
    }

    private func screenshot(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
