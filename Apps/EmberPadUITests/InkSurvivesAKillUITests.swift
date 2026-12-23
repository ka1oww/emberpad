import XCTest

/// EP239: the app dies in the middle of writing that never pauses, and the ink is there when it opens again. The app
/// writes on the open worksheet itself (`-EmberPadUITestKillWhileWriting`: a UI test's touches are a finger's, which
/// does not write), then sends itself SIGKILL, so none of the saves that leaving the app makes can run.
final class InkSurvivesAKillUITests: XCTestCase {
    func testInkWrittenWithoutAPauseSurvivesTheAppBeingKilled() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-EmberPadUITestWorksheet", "-EmberPadUITestKillWhileWriting"]
        app.launch()
        let folder = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "UI Test, folder")).firstMatch
        let card = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Toolbar Drag")).firstMatch
        for _ in 0..<3 where !card.exists {
            if folder.waitForExistence(timeout: 30) { folder.tap() }
            if card.waitForExistence(timeout: 15) { break }
        }
        XCTAssertTrue(card.exists, "the synthetic worksheet is in the library")
        card.tap()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 60), "the app ended itself while writing")

        app.launchArguments = ["-EmberPadUITestWorksheet", "-EmberPadUITestKeepLibrary", "-EmberPadUITestInkAfterKill"]
        app.launch()
        let marker = app.staticTexts["UITestInkAfterKill"]
        XCTAssertTrue(marker.waitForExistence(timeout: 30), "the app opened again and read what it wrote before")
        let words = marker.label.split(separator: " ").compactMap { Int($0) }
        XCTAssertEqual(words.count, 3, marker.label)
        let (written, due, saved) = (words[0], words[1], words[2])
        XCTAssertGreaterThan(due, 20, "the writing went on long enough to judge: \(marker.label)")
        XCTAssertGreaterThanOrEqual(saved, due, "ink older than the save's five seconds is on disk: \(marker.label)")
        XCTAssertLessThan(saved, written, "the app died before the writing paused, so its last strokes are not: \(marker.label)")
    }
}
