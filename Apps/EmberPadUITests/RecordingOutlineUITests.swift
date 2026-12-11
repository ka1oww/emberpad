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

    /// EP214: a finger drags the box by its grip, instead of the page being zoomed and scrolled into it. It only moves,
    /// at its own size; it stays where it was left across a relaunch, and a double tap on the grip puts it back.
    func testTheBoxIsMovedByAFingerAndKeptAcrossALaunch() {
        openWorksheet()
        setOutline()
        XCTAssertTrue(guide.waitForExistence(timeout: 10))
        let grip = app.descendants(matching: .any)["RecordingColumnGuide.Move"].firstMatch
        XCTAssertTrue(grip.waitForExistence(timeout: 10), "the box has a grip")
        XCTAssertFalse(app.descendants(matching: .any)["RecordingColumnGuide.Resize"].exists, "and nothing that sizes it")
        let start = grip.frame
        XCTAssertFalse(app.otherElements["Tools"].frame.intersects(start), "the tool palette does not cover the grip")

        // Moved by its grip, right and down: as far as the finger went, less the few points a drag takes to start.
        drag(grip, by: CGVector(dx: 160, dy: 30))
        XCTAssertEqual(grip.frame.midX - start.midX, 160, accuracy: 25, "moved right")
        XCTAssertGreaterThan(grip.frame.midY, start.midY + 15, "and down")
        XCTAssertTrue(app.otherElements["Tools"].exists, "the worksheet is still open")
        screenshot("TikTok outline moved")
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
        let back = NSPredicate { _, _ in abs(grip.frame.midX - start.midX) < 2 && abs(grip.frame.midY - start.midY) < 2 }
        expectation(for: back, evaluatedWith: nil)
        waitForExpectations(timeout: 10)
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
