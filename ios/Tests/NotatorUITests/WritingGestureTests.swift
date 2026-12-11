import XCTest

@MainActor
final class WritingGestureTests: XCTestCase {
    func testPersonalPenKeepsVerticalStrokesAndOnlyAppliesThePreviewedSuggestion() throws {
        let app = XCUIApplication()
        app.launch()
        let pen = app.buttons["Pen"].firstMatch
        try requireVisible(pen)
        pen.tap()
        let setup = app.buttons["Personalize"].firstMatch
        if !setup.waitForExistence(timeout: 2) { pen.tap() }
        try requireVisible(setup)
        setup.tap()

        let pad = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Handwriting sample")).firstMatch
        try requireVisible(pad)
        let clear = app.buttons["Clear"].firstMatch
        let apply = app.buttons["Apply"].firstMatch
        let top = pad.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.12))
        let bottom = pad.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.88))
        for (start, end) in [(bottom, top), (top, bottom)] {
            XCTAssertFalse(clear.isEnabled)
            start.press(forDuration: 0.04, thenDragTo: end, withVelocity: XCUIGestureVelocity(rawValue: 290),
                        thenHoldForDuration: 0.02)
            XCTAssertTrue(clear.isEnabled)
            XCTAssertTrue(apply.isEnabled)
            app.buttons["Current"].firstMatch.tap()
            XCTAssertFalse(apply.isEnabled)
            app.buttons["Suggested"].firstMatch.tap()
            XCTAssertTrue(apply.isEnabled)
            clear.tap()
        }
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(pad.waitForNonExistence(timeout: 3))
    }

    func testTwoFingerPinchShowsZoomAndReturnsToFit() throws {
        let app = XCUIApplication()
        app.launch()
        try requireVisible(app.buttons["Pen"].firstMatch)
        let zoom = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Zoom '")).firstMatch
        if zoom.exists { zoom.tap() }
        app.pinch(withScale: 1.65, velocity: 1.2)
        try requireVisible(zoom)
        zoom.tap()
        XCTAssertTrue(zoom.waitForNonExistence(timeout: 3))
    }

    private func requireVisible(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) throws {
        guard element.waitForExistence(timeout: 5) else {
            XCTFail("Missing \(element)", file: file, line: line)
            throw CancellationError()
        }
    }
}
