//
//  CardDetailSheetUITests.swift
//  CluecoseUITests
//
//  The per-card analytics sheets: every home card has a top-right arrow that
//  opens that card's detail sheet. These tests launch the app with the
//  UI-test-only hook `-cluecose.cardDetailTest <kind>` so each of the eight
//  sheets can be opened deterministically, and assert that the sheet's
//  navigation title and the honesty footer both render. One extra test taps
//  the real arrow on the home screen to cover the actual wiring (not just
//  the hook).
//
//  Demo mode is ON by default on the simulator, so the cards and their data
//  are present without a sensor. Run with:
//    xcodebuild test -project Cluecose.xcodeproj -scheme CluecoseUITests \
//      -destination 'platform=iOS Simulator,name=iPhone 17' \
//      -derivedDataPath build/dd-sim CODE_SIGNING_ALLOWED=NO
//

import XCTest

final class CardDetailSheetUITests: XCTestCase {
    private var app: XCUIApplication!

    /// Every `CardKind` with its expected navigation-title string, in the
    /// same order the enum declares them.
    private static let sheets: [(kind: String, title: String)] = [
        ("hero", "Today"),
        ("stats24h", "Last 24 hours"),
        ("burnMode", "Metabolic state"),
        ("metrics", "24 h metrics"),
        ("history", "Glucose, last 48 h"),
        ("tips", "Tips"),
        ("food", "Food"),
        ("patterns", "Learn"),
    ]

    /// The footer that must appear at the bottom of EVERY detail sheet.
    private static let footer = "Estimates and indices computed on-device from your glucose and logged meals. Not a medical device; not medical advice."

    override func setUp() {
        super.setUp()
        app = XCUIApplication()
        continueAfterFailure = false
    }

    // MARK: Helpers

    private func launchCardDetail(_ kind: String) {
        app.launchArguments = ["-cluecose.cardDetailTest", kind]
        app.launch()
    }

    private func assertSheetIsUp(titled title: String) {
        let bar = app.navigationBars[title]
        XCTAssertTrue(
            bar.waitForExistence(timeout: 20),
            "Detail sheet titled \"\(title)\" did not appear (20 s timeout)"
        )
        XCTAssertTrue(
            app.staticTexts[Self.footer].waitForExistence(timeout: 5),
            "Honesty footer missing in the \"\(title)\" sheet"
        )
    }

    private func dismissSheet(titled title: String) {
        let done = app.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5), "Done button missing in \"\(title)\" sheet")
        guard done.exists else { return }
        done.tap()
        // Let the sheet-dismiss animation finish before asserting.
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertFalse(
            app.navigationBars[title].exists,
            "Sheet \"\(title)\" did not dismiss via Done"
        )
    }

    // MARK: Tests

    /// All eight detail sheets open (via the test hook), show their title and
    /// the honesty footer, and dismiss with Done.
    func testEveryCardDetailSheetOpensRendersAndDismisses() {
        for sheet in Self.sheets {
            launchCardDetail(sheet.kind)
            assertSheetIsUp(titled: sheet.title)
            dismissSheet(titled: sheet.title)
        }
    }

    /// The real path: the top-right arrow on the hero card (no launch hook —
    /// a plain launch) opens the "Today" sheet.
    func testHeroArrowOpensSheet() {
        app.launchArguments = []
        app.launch()

        let arrow = app.buttons["Open today details"]
        XCTAssertTrue(
            arrow.waitForExistence(timeout: 25),
            "Hero detail arrow not found on the home screen (25 s timeout)"
        )
        arrow.tap()

        assertSheetIsUp(titled: "Today")
    }
}
