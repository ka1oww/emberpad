import XCTest

/// EP192: a page added to a notebook can be deleted again, from the page itself as GoodNotes does it: More (…), Delete
/// Page, then the confirmation. Before EP192 the only way was a long press on its thumbnail in Pages, so a grid page
/// added by mistake looked as if it could never go. A new grid notebook gets an A3 squared page from Add Page; Cancel
/// keeps it, Delete Page takes it away, and the notebook's own first page is never offered.
final class DeletePageUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        // A fresh library and fresh Add Page choice, as on a first run.
        app.launchArguments = ["-EmberPadUITestWorksheet", "-EmberPadUITestNotebooks"]
        app.launch()
    }

    /// The open notebook's title, whose value reads like "Page 2 of 2, saved".
    private var title: XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Grid Notebook")).firstMatch
    }

    private var pageValue: String { (title.value as? String) ?? "" }

    private func waitForPages(_ prefix: String, _ message: String) {
        let shown = NSPredicate { [weak self] _, _ in self?.pageValue.hasPrefix(prefix) ?? false }
        let reached = XCTWaiter().wait(for: [expectation(for: shown, evaluatedWith: NSObject())], timeout: 20)
        XCTAssertEqual(reached, .completed, "\(message) (\(pageValue))")
    }

    /// Opens More and returns its Delete Page row.
    private func openMoreDeletePage() -> XCUIElement {
        let more = app.buttons["More options"]
        XCTAssertTrue(more.waitForExistence(timeout: 10), "the header has More")
        more.tap()
        let row = app.buttons["Delete Page"]
        XCTAssertTrue(row.waitForExistence(timeout: 10), "More has Delete Page")
        return row
    }

    /// Taps More's Delete Page and returns the confirmation. A loaded simulator can drop the tap while the menu is
    /// still coming in, which leaves the menu open with no alert, so the row is tapped again while it is still there.
    private func askToDelete(_ row: XCUIElement, page: Int) -> XCUIElement {
        let alert = app.alerts["Delete page \(page)?"]
        for _ in 0..<3 {
            if row.exists { row.tap() }
            if alert.waitForExistence(timeout: 10) { break }
        }
        return alert
    }

    /// Closes an open menu without choosing anything, and waits until it has gone.
    private func closeMenu() {
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).tap()
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: app.buttons["Delete Page"])
        wait(for: [gone], timeout: 15)
    }

    func testMoreDeletePageAsksThenDeletesTheAddedGridPage() throws {
        let newMenu = app.buttons["New"]
        XCTAssertTrue(newMenu.waitForExistence(timeout: 30), "the library toolbar has New (+)")
        newMenu.tap()
        let gridNotebook = app.buttons["Grid Notebook"]
        XCTAssertTrue(gridNotebook.waitForExistence(timeout: 10), "New offers Grid Notebook")
        gridNotebook.tap()
        XCTAssertTrue(app.otherElements["Tools"].waitForExistence(timeout: 30), "the notebook opened with its tools")
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        waitForPages("Page 1 of 1", "a new grid notebook has one page")

        // The notebook's own first page cannot be deleted.
        var row = openMoreDeletePage()
        XCTAssertFalse(row.isEnabled, "the notebook's own page is never offered for deleting")
        closeMenu()

        // Add Page puts an A3 squared page after the one in view and turns to it.
        app.buttons["Add Page"].firstMatch.tap()
        let a3 = app.buttons["Add A3 · Squared page"].firstMatch
        XCTAssertTrue(a3.waitForExistence(timeout: 5), "Add Page offers A3 squared")
        a3.tap()
        waitForPages("Page 2 of 2", "the grid page was added and is in view")

        // Cancel keeps it.
        row = openMoreDeletePage()
        XCTAssertTrue(row.isEnabled, "an added page can be deleted")
        var alert = askToDelete(row, page: 2)
        XCTAssertTrue(alert.exists, "a confirmation naming the page comes first")
        alert.buttons["Cancel"].tap()
        XCTAssertFalse(alert.waitForExistence(timeout: 2))
        XCTAssertTrue(pageValue.hasPrefix("Page 2 of 2"), "Cancel keeps the page (\(pageValue))")

        // Confirmed, it goes, and the notebook is back to its one page.
        row = openMoreDeletePage()
        alert = askToDelete(row, page: 2)
        XCTAssertTrue(alert.exists)
        alert.buttons["Delete Page"].tap()
        waitForPages("Page 1 of 1", "the added page was deleted")
        row = openMoreDeletePage()
        XCTAssertFalse(row.isEnabled, "the page left is the notebook's own, which stays")
        closeMenu()
    }
}
