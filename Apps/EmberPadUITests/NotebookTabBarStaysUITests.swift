import XCTest

/// EP207: the tab bar stays where the teacher scrolled it. A tap on a tab, even one cut off at the bar's edge, switches
/// notebooks without moving the bar; so do Focus mode's exit, Back to the library and the same notebook reopened while
/// its tab is on the bar, and a turn of the iPad (scrolled no further than a landscape bar can go). A notebook opened from the library whose tab is off the bar is brought into view by the least
/// scroll, never snapped to either end. Real touches, on EP121's notebooks plus eight one-page notebooks, all already
/// open as tabs (`-EmberPadUITestManyTabs`), so the bar holds ten tabs and scrolls.
final class NotebookTabBarStaysUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        app.launchArguments = ["-EmberPadUITestWorksheet", "-EmberPadUITestNotebooks", "-EmberPadUITestManyTabs"]
        app.launch()
    }

    override func tearDownWithError() throws { XCUIDevice.shared.orientation = .portrait }

    private static let names = ["Toolbar Drag", "Second Notebook"] + (1...8).map { "Tab Notebook \($0)" }

    private var tools: XCUIElement { app.otherElements["Tools"] }
    private var bar: XCUIElement { app.scrollViews["notebook-tabs"] }
    private var tabs: XCUIElementQuery { app.buttons.matching(identifier: "notebook-tab") }
    private var title: XCUIElement { app.buttons.matching(NSPredicate(format: "value BEGINSWITH %@", "Page ")).firstMatch }

    /// A tab reads "<title>, tab".
    private func tab(_ name: String) -> XCUIElement { tabs.matching(NSPredicate(format: "label == %@", "\(name), tab")).firstMatch }

    /// Opens `name` from its library card. A lost synthesized tap is made again.
    private func open(_ name: String) {
        let folder = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "UI Test, folder")).firstMatch
        let card = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name))
            .matching(NSPredicate(format: "identifier != %@", "notebook-tab")).firstMatch
        for _ in 0..<3 where !card.exists {
            if folder.waitForExistence(timeout: 5) { folder.tap() }
            if card.waitForExistence(timeout: 10) { break }
        }
        XCTAssertTrue(card.waitForExistence(timeout: 30), "\(name) is in the library")
        sleep(1)
        card.tap()
        if !tools.waitForExistence(timeout: 20), card.exists, card.isHittable { card.tap() }
        XCTAssertTrue(tools.waitForExistence(timeout: 30), "\(name) opened with its tools")
        waitForTitle(name)
    }

    private func waitForTitle(_ name: String) {
        expectation(for: NSPredicate(format: "label BEGINSWITH %@", name), evaluatedWith: title)
        waitForExpectations(timeout: 20)
    }

    /// Every tab's frame on the screen, by name, read in one snapshot of the bar.
    private func frames() throws -> [String: CGRect] {
        var found: [String: CGRect] = [:]
        func walk(_ element: XCUIElementSnapshot) {
            if element.identifier == "notebook-tab", element.label.hasSuffix(", tab") {
                found[String(element.label.dropLast(", tab".count))] = element.frame
            }
            element.children.forEach(walk)
        }
        walk(try bar.snapshot())
        XCTAssertEqual(Set(found.keys), Set(Self.names), "every tab is on the bar")
        return found
    }

    /// Where every tab sits across the screen, by name.
    private func positions() throws -> [String: CGFloat] { try frames().mapValues(\.minX) }

    private func assertUnmoved(_ before: [String: CGFloat], _ what: String,
                               file: StaticString = #filePath, line: UInt = #line) throws {
        let after = try positions()
        for name in Self.names {
            XCTAssertEqual(after[name]!, before[name]!, accuracy: 1,
                           "\(what): \(name)'s tab moved from \(before[name]!) to \(after[name]!)", file: file, line: line)
        }
    }

    /// After a tap on a tab: the bar did not scroll, and the tapped tab is still under the finger. The tab in front has
    /// a bold title, so a tab whose title is long enough changes width as it comes forward or goes behind and moves the
    /// tabs after it; the first tab, never in front in these tests, shows how far the bar is scrolled, to the point.
    private func assertNotScrolled(_ before: [String: CGFloat], tapped name: String, at point: CGFloat,
                                   file: StaticString = #filePath, line: UInt = #line) throws {
        let after = try frames()
        let first = Self.names[0]
        XCTAssertEqual(after[first]!.minX, before[first]!, accuracy: 1,
                       "tapping \(name) scrolled the bar: the first tab moved from \(before[first]!) to \(after[first]!.minX)",
                       file: file, line: line)
        XCTAssertTrue(after[name]!.minX <= point && point <= after[name]!.maxX,
                      "\(name)'s tab left the finger at \(point): \(after[name]!)", file: file, line: line)
    }

    /// Lets any scroll the app might start run its course before the bar is measured.
    private func settle() { usleep(800_000) }

    /// Taps the part of `name`'s tab that shows on the bar, by coordinate, so XCUITest does not scroll it into view.
    /// Returns where across the screen it tapped.
    @discardableResult
    private func tapVisiblePart(of name: String) -> CGFloat {
        let frame = tab(name).frame.intersection(bar.frame)
        XCTAssertFalse(frame.isNull || frame.width < 20, "\(name)'s tab shows on the bar")
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
        return frame.midX
    }

    /// A finger drag along the bar, by `dx` points (negative scrolls toward the tabs on the right).
    private func dragBar(by dx: CGFloat) {
        let from = bar.coordinate(withNormalizedOffset: CGVector(dx: dx < 0 ? 0.8 : 0.2, dy: 0.5))
        from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: dx, dy: 0)),
                   withVelocity: .slow, thenHoldForDuration: 0.5)
        settle()
    }

    /// Opens the second notebook, whose card is first in the library (by name), and scrolls the bar into its middle:
    /// tabs cut off on both sides.
    private func barScrolledToTheMiddle() {
        open("Second Notebook")
        XCTAssertEqual(tabs.count, Self.names.count, "every notebook is a tab")
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(tab("Tab Notebook 8").frame.minX, bar.frame.maxX, "the tabs do not fit: the bar scrolls")
        // Not as far as a landscape bar, wider, can scroll: turning the iPad must not run the bar out of room.
        dragBar(by: -bar.frame.width * 0.35)
        XCTAssertLessThan(tab("Toolbar Drag").frame.maxX, bar.frame.minX + 1, "scrolled past the first tab")
        XCTAssertGreaterThan(tab("Tab Notebook 8").frame.minX, bar.frame.maxX - 1, "the last tab is still off the bar")
    }

    /// The tab wholly on the bar nearest its middle.
    private func middleTab() throws -> String {
        let shown = bar.frame
        let at = try frames()
        let whole = Self.names.filter { at[$0]!.minX >= shown.minX && at[$0]!.maxX <= shown.maxX }
        return try XCTUnwrap(whole.min { abs(at[$0]!.midX - shown.midX) < abs(at[$1]!.midX - shown.midX) },
                             "a tab is wholly on the bar")
    }

    private func screenshot(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// The report that started EP207: a tap on a tab flushed the bar to the right.
    func testTappingATabLeavesTheBarWhereItWas() throws {
        barScrolledToTheMiddle()
        let before = try positions()
        screenshot("bar scrolled to the middle")

        // A tab wholly on the bar, near its middle.
        let target = try middleTab()
        let tapped = tapVisiblePart(of: target)
        waitForTitle(target)
        XCTAssertTrue(tab(target).isSelected)
        settle()
        screenshot("after tapping \(target)")
        try assertNotScrolled(before, tapped: target, at: tapped)

        // A tab cut off at one of the bar's edges.
        let shown = bar.frame
        let at = try frames()
        let cut = try XCTUnwrap(Self.names.dropFirst().first {
            let visible = at[$0]!.intersection(shown)
            return !visible.isNull && visible.width >= 20 && visible.width < at[$0]!.width - 1
        }, "a tab is cut off at an edge of the bar")
        let tappedCut = tapVisiblePart(of: cut)
        waitForTitle(cut)
        XCTAssertTrue(tab(cut).isSelected)
        settle()
        try assertNotScrolled(before, tapped: cut, at: tappedCut)
    }

    /// The bar is drawn afresh when Focus mode ends, when the notebook is reopened from the library, and when the iPad
    /// turns; each time it comes back where it was.
    func testTheBarKeepsItsPlaceWhenItIsDrawnAgain() throws {
        barScrolledToTheMiddle()
        let target = try middleTab()
        tapVisiblePart(of: target)
        waitForTitle(target)
        settle()
        let before = try positions()

        app.buttons["Focus mode"].tap()
        let exit = tools.buttons["Exit Focus mode"]
        XCTAssertTrue(exit.waitForExistence(timeout: 10))
        XCTAssertFalse(bar.exists, "Focus hides the tab bar")
        exit.tap()
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        settle()
        try assertUnmoved(before, "leaving Focus mode")

        app.buttons["Back"].tap()
        XCTAssertTrue(tools.waitForNonExistence(timeout: 10), "back in the library")
        open(target)
        settle()
        try assertUnmoved(before, "reopening \(target), its tab on the bar, from the library")

        XCUIDevice.shared.orientation = .landscapeLeft
        settle()
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        settle()
        try assertUnmoved(before, "turning the iPad and back")
    }

    /// A notebook opened from its library card whose tab is off the bar comes into view by the least scroll: its tab
    /// just fits at the bar's edge, and the tabs past it stay off the bar.
    func testOpeningFromTheLibraryBringsItsTabIntoViewByTheLeastScroll() {
        barScrolledToTheMiddle()
        dragBar(by: -bar.frame.width * 2)
        XCTAssertLessThan(tab("Second Notebook").frame.maxX, bar.frame.minX, "the second tab is off the bar")

        app.buttons["Back"].tap()
        XCTAssertTrue(tools.waitForNonExistence(timeout: 10), "back in the library")
        open("Second Notebook")
        settle()
        let shown = tab("Second Notebook").frame
        XCTAssertGreaterThanOrEqual(shown.minX, bar.frame.minX - 1, "its tab is wholly on the bar")
        XCTAssertLessThanOrEqual(shown.minX, bar.frame.minX + 48, "at the bar's left edge, the least scroll from where it was")
        XCTAssertLessThan(tab("Toolbar Drag").frame.maxX, bar.frame.minX + 1, "the first tab stays off the bar")
    }
}
