import XCTest

final class MoveToFolderUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        app.launchArguments = ["-EmberPadUITestWorksheet", "-EmberPadUITestMoveFolders"]
        app.launch()
    }

    private func button(_ prefix: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
    }

    private func openLooseMenu() {
        let unfiled = button("Unfiled, folder")
        XCTAssertTrue(unfiled.waitForExistence(timeout: 30))
        unfiled.tap()
        let paper = button("Paper 3.pdf")
        XCTAssertTrue(paper.waitForExistence(timeout: 20))
        paper.press(forDuration: 1)
        XCTAssertTrue(app.buttons["Move to Folder"].waitForExistence(timeout: 10))
        app.buttons["Move to Folder"].tap()
    }

    func testMoveOffersExistingSubfoldersAndCollisionCancelThenKeepBothSurvivesRelaunch() {
        openLooseMenu()
        let destination = app.buttons["Chemistry › ADDITIONAL QUESTIONS › CONCEPT REVIEW"]
        XCTAssertTrue(destination.waitForExistence(timeout: 10))
        destination.tap()
        let alert = app.alerts["A worksheet with this name is already here"]
        XCTAssertTrue(alert.waitForExistence(timeout: 10))
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(destination.exists, "cancel leaves the picker and original in place")
        destination.tap()
        XCTAssertTrue(alert.waitForExistence(timeout: 10))
        alert.buttons["Keep Both"].tap()
        let libraryReturned = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.navigationBars["Move to Folder"])
        XCTAssertEqual(XCTWaiter.wait(for: [libraryReturned], timeout: 15), .completed)

        app.terminate()
        app.launchArguments += ["-EmberPadUITestKeepLibrary"]
        app.launch()
        // All subjects is the initial library scope on relaunch; search includes every folder.
        let chemistry = button("Chemistry, folder")
        XCTAssertTrue(chemistry.waitForExistence(timeout: 30))
        chemistry.tap()
        let additional = button("ADDITIONAL QUESTIONS, folder")
        XCTAssertTrue(additional.waitForExistence(timeout: 15)); additional.tap()
        let review = button("CONCEPT REVIEW, folder")
        XCTAssertTrue(review.waitForExistence(timeout: 15)); review.tap()
        XCTAssertTrue(button("Paper 3 (2).pdf").waitForExistence(timeout: 15))
        XCTAssertTrue(button("Mac Paper").exists, "the existing Mac PDF was kept")
        XCTAssertFalse(button("Unfiled").exists, "Inbox replay did not recreate Unfiled")
    }

    func testMacDeliveredWorksheetHasNoMoveAction() {
        let chemistry = button("Chemistry, folder")
        XCTAssertTrue(chemistry.waitForExistence(timeout: 30)); chemistry.tap()
        let additional = button("ADDITIONAL QUESTIONS, folder")
        XCTAssertTrue(additional.waitForExistence(timeout: 15)); additional.tap()
        let review = button("CONCEPT REVIEW, folder")
        XCTAssertTrue(review.waitForExistence(timeout: 15)); review.tap()
        let mac = button("Mac Paper")
        XCTAssertTrue(mac.waitForExistence(timeout: 15)); mac.press(forDuration: 1)
        XCTAssertTrue(app.buttons["Archive"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Move to Folder"].exists)
    }
    func testGridNotebookHasNoMoveAction() {
        let folder = button("Grid Notebooks, folder")
        XCTAssertTrue(folder.waitForExistence(timeout: 30)); folder.tap()
        let grid = button("Grid Notebook,")
        XCTAssertTrue(grid.waitForExistence(timeout: 15)); grid.press(forDuration: 1)
        XCTAssertTrue(app.buttons["Rename…"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Move to Folder"].exists)
    }

}
