import XCTest

/// EP198: real UIKit touches on synthetic notebooks only. The worksheet gains the whole top of the screen,
/// keeps its drawing tools and copy flip, and restores its chrome without changing notebooks.
final class FocusModeUITests: XCTestCase {
    private var app: XCUIApplication!
    private var tools: XCUIElement { app.otherElements["Tools"] }

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        app.launchArguments = ["-EmberPadUITestWorksheet", "-EmberPadUITestNotebooks", "-EmberPadUITestAnswerKey"]
        app.launch()
    }

    override func tearDownWithError() throws { XCUIDevice.shared.orientation = .portrait }

    private func openWorksheet() {
        let folder = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "UI Test, folder")).firstMatch
        let card = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Toolbar Drag")).firstMatch
        for _ in 0..<3 where !card.exists {
            if folder.waitForExistence(timeout: 5) { folder.tap() }
            if card.waitForExistence(timeout: 10) { break }
        }
        XCTAssertTrue(card.waitForExistence(timeout: 15))
        card.tap()
        XCTAssertTrue(tools.waitForExistence(timeout: 30))
    }

    private func screenshot(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testFocusHidesAndRestoresBarsAndCarriesOnlyTheRequestedControls() {
        openWorksheet()
        let enter = app.buttons["Focus mode"]
        XCTAssertTrue(enter.waitForExistence(timeout: 10), "the title bar offers Focus")
        XCTAssertTrue(app.buttons["Back"].exists)
        screenshot("normal worksheet")
        enter.tap()
        let exit = tools.buttons["Exit Focus mode"]
        XCTAssertTrue(exit.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Back"].exists)
        XCTAssertFalse(app.statusBars.firstMatch.exists, "the system status bar is hidden")
        XCTAssertFalse(app.buttons["Pages"].exists)
        XCTAssertFalse(app.buttons["Add Page"].exists)
        XCTAssertFalse(app.buttons["Search"].exists)
        XCTAssertFalse(app.scrollViews["notebook-tabs"].exists)
        XCTAssertLessThan(tools.frame.minY, 40, "palette reaches the top with the status bar gone")
        for label in ["Fountain pen", "Eraser", "Highlighter", "Lasso", "Laser pointer", "Undo", "Redo"] {
            XCTAssertTrue(tools.buttons[label].exists, "Focus keeps \(label)")
        }
        screenshot("focused worksheet")
        exit.tap()
        XCTAssertTrue(enter.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Back"].exists)
        XCTAssertTrue(app.buttons["Pages"].exists)
        XCTAssertGreaterThan(tools.frame.minY, 100, "tabs, title and status bar are restored")
    }

    /// EP206: catches a missing or unwired More-menu action without synthesizing four-finger touches.
    func testMoreMenuEntersFocusAndPaletteExitRestoresBars() {
        openWorksheet()
        let tabs = app.scrollViews["notebook-tabs"]
        XCTAssertTrue(tabs.exists)
        XCTAssertTrue(app.buttons["Back"].exists)
        let normalPaletteTop = tools.frame.minY

        app.buttons["More options"].tap()
        // Scope to the menu so the existing header button cannot satisfy this lookup.
        let enter = app.collectionViews.buttons["Focus mode"]
        XCTAssertTrue(enter.waitForExistence(timeout: 10))
        screenshot("More menu offers Focus mode")
        enter.tap()

        let exit = tools.buttons["Exit Focus mode"]
        XCTAssertTrue(exit.waitForExistence(timeout: 10))
        XCTAssertTrue(exit.isHittable, "Focus keeps its visible palette exit")
        XCTAssertFalse(tabs.exists)
        XCTAssertFalse(app.buttons["Back"].exists)
        XCTAssertFalse(app.buttons["More options"].exists)
        XCTAssertFalse(app.statusBars.firstMatch.exists)
        XCTAssertLessThan(tools.frame.minY, 40, "the page and palette gain the status-bar area")
        screenshot("Focus entered through More menu")

        exit.tap()
        XCTAssertTrue(app.buttons["More options"].waitForExistence(timeout: 10))
        XCTAssertTrue(tabs.exists)
        XCTAssertTrue(app.buttons["Back"].exists)
        XCTAssertEqual(tools.frame.minY, normalPaletteTop, accuracy: 2, "normal chrome space is restored")
        XCTAssertFalse(exit.exists)
    }

    func testFocusBarsInLandscape() {
        XCUIDevice.shared.orientation = .landscapeLeft
        testFocusHidesAndRestoresBarsAndCarriesOnlyTheRequestedControls()
    }

    func testFocusKeepsThePaletteAtItsSideDock() {
        openWorksheet()
        let window = app.windows.firstMatch
        tools.buttons["Eraser"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.65)),
                   withVelocity: .default, thenHoldForDuration: 0.3)
        XCTAssertGreaterThan(tools.frame.minX, window.frame.midX)
        XCTAssertGreaterThan(tools.frame.height, tools.frame.width)
        app.buttons["Focus mode"].tap()
        XCTAssertTrue(tools.buttons["Exit Focus mode"].waitForExistence(timeout: 10))
        XCTAssertGreaterThan(tools.frame.minX, window.frame.midX)
        XCTAssertGreaterThan(tools.frame.height, tools.frame.width)
        XCTAssertTrue(tools.buttons["TeacherCopyFlip"].isHittable)
        tools.buttons["Exit Focus mode"].tap()
        XCTAssertTrue(app.buttons["Focus mode"].waitForExistence(timeout: 10))
        XCTAssertGreaterThan(tools.frame.minX, window.frame.midX)
        screenshot("Focus preserves the right dock")
    }

    func testFocusPaletteFlipsToTeacherAndBack() {
        openWorksheet()
        app.buttons["Focus mode"].tap()
        let flip = tools.buttons["TeacherCopyFlip"]
        XCTAssertTrue(flip.waitForExistence(timeout: 10))
        XCTAssertEqual(flip.value as? String, "Student copy")
        flip.tap()
        XCTAssertTrue(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Teacher copy"), object: flip)], timeout: 10) == .completed)
        XCTAssertTrue(tools.buttons["Exit Focus mode"].exists)
        screenshot("Teacher copy in Focus")
        flip.tap()
        XCTAssertTrue(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Student copy"), object: flip)], timeout: 10) == .completed)
    }

    func testRetiredToolsAreAbsentInNormalAndFocusPalettes() {
        openWorksheet()
        for focused in [false, true] {
            if focused { app.buttons["Focus mode"].tap() }
            XCTAssertFalse(tools.buttons["Shapes"].exists)
            XCTAssertFalse(tools.buttons["Text, coming later"].exists)
            XCTAssertFalse(tools.buttons["Image, coming later"].exists)
            XCTAssertTrue(tools.buttons["Lasso"].exists)
        }
    }

    func testFourFingerTapOnTheExposedPDFPageEntersFocus() throws {
        openWorksheet()
        let window = app.windows.firstMatch.frame
        let page = try XCTUnwrap(app.otherElements.allElementsBoundByIndex.first { element in
            let frame = element.frame
            return frame.minY > 100 && frame.width > window.width * 0.8
                && frame.width < window.width - 1 && frame.height > window.height * 0.5
        }, "PDFKit exposes its page container")
        print("EP198 exposed PDF page: \(page.debugDescription)")
        page.tap(withNumberOfTaps: 1, numberOfTouches: 4)
        XCTAssertTrue(tools.buttons["Exit Focus mode"].waitForExistence(timeout: 10))
        tools.buttons["Exit Focus mode"].tap()
        XCTAssertTrue(app.buttons["Focus mode"].waitForExistence(timeout: 10))
    }

    func testScrollingOntoTeachRecordingRestoresBarsAndKeepsTheRecordingFrame() {
        app.terminate()
        app.launchArguments.append("-EmberPadUITestFocusRecording")
        app.launch()
        openWorksheet()
        app.buttons["Focus mode"].tap()
        XCTAssertTrue(tools.buttons["Exit Focus mode"].waitForExistence(timeout: 10))
        let guide = app.otherElements["RecordingColumnGuide"]
        let window = app.windows.firstMatch
        for _ in 0..<4 where !guide.exists {
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.8))
                .press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.4)),
                       withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        XCTAssertTrue(guide.waitForExistence(timeout: 10))
        XCTAssertFalse(tools.buttons["Exit Focus mode"].exists)
        XCTAssertTrue(app.buttons["Back"].exists)
        XCTAssertFalse(app.buttons["Focus mode"].exists)
        XCTAssertGreaterThan(guide.frame.minY, 100, "the recording column uses the normal worksheet frame")
        screenshot("Teach Recording restores normal framing")
        for _ in 0..<4 where !app.buttons["Focus mode"].exists {
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.35))
                .press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.8)),
                       withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        XCTAssertTrue(app.buttons["Focus mode"].waitForExistence(timeout: 10))
        XCTAssertFalse(tools.buttons["Exit Focus mode"].exists, "returning to notes offers Focus without reentering it")
    }

    func testRecordingPagesDoesNotOfferFocus() {
        let new = app.buttons["New"]
        XCTAssertTrue(new.waitForExistence(timeout: 30))
        new.tap()
        app.buttons["Recording Pages"].tap()
        XCTAssertTrue(app.otherElements["RecordingColumnGuide"].waitForExistence(timeout: 30))
        XCTAssertFalse(app.buttons["Focus mode"].exists)
        XCTAssertFalse(tools.buttons["Exit Focus mode"].exists)
        XCTAssertTrue(app.buttons["Back"].exists)
        screenshot("Recording Pages keeps its bars")
    }
}
