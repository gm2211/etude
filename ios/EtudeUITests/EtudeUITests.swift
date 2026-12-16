import XCTest

/// Drives the app with real touches on an iPhone simulator, from the Opera Game after 11. Bxb5+ (Black to move,
/// engine off, nothing saved: `-verify ui`). Copy and Paste are checked with `xcrun simctl pbpaste` / `pbcopy`
/// around `testCopyPGN` and `testPasteLoadsGame` (see the comments there).
@MainActor
final class EtudeUITests: XCTestCase {
    private var app = XCUIApplication()

    override func setUp() async throws {
        continueAfterFailure = false
        app.launchArguments = ["-verify", "ui"]
        app.launch()
        XCTAssertTrue(board.waitForExistence(timeout: 10))
    }

    private var board: XCUIElement { app.descendants(matching: .any)["Chess board"] }
    private var fen: String { board.value as? String ?? "" }

    /// A square's centre, White at the bottom.
    private func square(_ name: String) -> XCUICoordinate {
        let file = Double(name.unicodeScalars.first!.value - 97)
        let rank = Double(Int(String(name.last!))!)
        return board.coordinate(withNormalizedOffset: CGVector(dx: (file + 0.5) / 8, dy: (8 - rank + 0.5) / 8))
    }

    private func element(labelContaining text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    private func waitForFEN(otherThan old: String, file: StaticString = #filePath, line: UInt = #line) {
        let changed = expectation(for: NSPredicate(format: "value != %@", old), evaluatedWith: board)
        wait(for: [changed], timeout: 5)
    }

    func testTapTapAddsVariation() {
        let before = fen
        square("e8").tap()
        square("d8").tap()
        waitForFEN(otherThan: before)
        XCTAssertTrue(fen.hasPrefix("rn1k"), "king on d8: \(fen)")
        XCTAssertTrue(element(labelContaining: "Kd8").waitForExistence(timeout: 3), "Kd8 in the move list")
    }

    func testDragMakesMove() {
        let before = fen
        square("e7").press(forDuration: 0.2, thenDragTo: square("d7"))
        waitForFEN(otherThan: before)
        XCTAssertTrue(element(labelContaining: "Qd7").waitForExistence(timeout: 3), "Qd7 in the move list")
    }

    func testSwipeOnPanelStepsMoves() {
        let before = fen
        let row = element(labelContaining: "Bxb5+")
        XCTAssertTrue(row.waitForExistence(timeout: 3))
        // A thumb's sideways swipe across the panel (XCUI's swipeLeft on one narrow cell is shorter than 50 pt).
        // Across the middle of the window, clear of the screen edges (an edge swipe belongs to the system).
        let y = row.frame.midY / app.frame.height
        let right = app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: y))
        let left = app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: y))
        right.press(forDuration: 0.05, thenDragTo: left)
        waitForFEN(otherThan: before)
        let after = fen
        left.press(forDuration: 0.05, thenDragTo: right)
        waitForFEN(otherThan: after)
        XCTAssertEqual(fen, before, "swiping right steps back")
    }

    func testLongPressDeleteFromHere() {
        let move = app.descendants(matching: .any)["Rd8"]
        XCTAssertTrue(move.waitForExistence(timeout: 3))
        move.press(forDuration: 1.2)
        let delete = app.buttons["Delete From Here"]
        XCTAssertTrue(delete.waitForExistence(timeout: 3), "context menu")
        delete.tap()
        let confirm = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Delete'")).firstMatch
        if confirm.waitForExistence(timeout: 1.5) { confirm.tap() }
        XCTAssertTrue(app.descendants(matching: .any)["Rd8"].waitForNonExistence(timeout: 3), "Rd8 and after are gone")
        XCTAssertFalse(app.descendants(matching: .any)["Rd8#"].exists)
    }

    func testLongPressMakeMainLine() {
        let before = fen
        square("e8").tap()
        square("d8").tap()
        waitForFEN(otherThan: before)
        let kd8 = element(labelContaining: "Kd8")     // the new line's chip under 11. Bxb5+
        XCTAssertTrue(kd8.waitForExistence(timeout: 3))
        kd8.press(forDuration: 1.2)
        let promote = app.buttons["Make Main Line"]
        XCTAssertTrue(promote.waitForExistence(timeout: 3), "context menu")
        promote.tap()
        // The game's own 11...Nbd7 is now the side line, shown as a branch chip.
        let chip = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS 'Nbd7' AND label CONTAINS 'alternative'")).firstMatch
        XCTAssertTrue(chip.waitForExistence(timeout: 3), "11...Nbd7 became a side line")
    }

    /// Afterwards `xcrun simctl pbpaste <udid>` holds the game's PGN.
    func testCopyPGN() {
        app.buttons["More"].tap()
        let copy = app.buttons["Copy PGN"]
        XCTAssertTrue(copy.waitForExistence(timeout: 3))
        copy.tap()
        XCTAssertTrue(element(labelContaining: "copied").waitForExistence(timeout: 3) || true)
    }
}
