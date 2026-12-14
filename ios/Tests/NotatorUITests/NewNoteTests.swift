import XCTest

@MainActor
final class NewNoteTests: XCTestCase {
    func testSidebarStaysPutAndNewNoteSeparatesTapFromHold() throws {
        let app = XCUIApplication()
        app.launch()
        let toggle = app.buttons["Toggle Library Sidebar"].firstMatch
        let newNote = app.buttons["New Note"].firstMatch
        let importPDF = app.buttons["Import PDF"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        let initialFrame = toggle.frame
        toggle.tap()
        XCTAssertTrue(newNote.waitForExistence(timeout: 3))
        XCTAssertEqual(toggle.frame, initialFrame)
        XCTAssertFalse(importPDF.exists)
        toggle.tap()
        XCTAssertTrue(newNote.waitForNonExistence(timeout: 3))
        XCTAssertEqual(toggle.frame, initialFrame)

        toggle.tap()
        newNote.tap()
        XCTAssertTrue(importPDF.waitForExistence(timeout: 3))
        app.buttons["Sepia"].firstMatch.tap()
        app.buttons["Cornell Sepia"].firstMatch.tap()
        XCTAssertTrue(newNote.waitForNonExistence(timeout: 3))

        toggle.tap()
        newNote.press(forDuration: 0.8)
        let recent = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Cornell · Sepia")).firstMatch
        XCTAssertTrue(recent.waitForExistence(timeout: 3))
        XCTAssertFalse(importPDF.exists)
        recent.tap()
        XCTAssertTrue(newNote.waitForNonExistence(timeout: 3))
        XCTAssertEqual(toggle.frame, initialFrame)
    }
}
