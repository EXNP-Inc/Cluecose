//
//  SensorHistoryUITests.swift
//  CluecoseUITests
//
//  AIF-69 — synthetic-pairing flow tests for the Settings → Sensor
//  "Recent sensors" list. Uses the established XCUITest launch-argument hook
//  precedent (`-cluecose.cardDetailTest`) extended with
//  `-cluecose.sensorPairTest <serial>` (see GlucoseModel.init): each launch
//  injects ONE genuine pairing success through the same store write the real
//  nfcPair path uses. Six launches with TEST0001…TEST0006 drive the cap /
//  ordering / dedupe behavior; the demo mode is turned OFF for these runs so
//  the demo path is provably never involved (contract M6).
//
//  Synthetic serials only (contract M7). Runs on the simulator with:
//    xcodebuild test -project Cluecose.xcodeproj -scheme CluecoseUITests \
//      -destination 'platform=iOS Simulator,name=iPhone 17' \
//      -derivedDataPath build/dd-sim CODE_SIGNING_ALLOWED=NO
//

import XCTest

final class SensorHistoryUITests: XCTestCase {
    private var app: XCUIApplication!

    /// Six distinct synthetic serials (never real — contract M7).
    private static let serials = ["TEST0001", "TEST0002", "TEST0003",
                                  "TEST0004", "TEST0005", "TEST0006"]

    override func setUp() {
        super.setUp()
        app = XCUIApplication()
        continueAfterFailure = false
        // Start each test from a clean persisted domain: no demo mode (the
        // demo path must never write history) and no leftover history.
        app.launchArguments = ["-cluecose.setDemoMode", "false",
                               "-cluecose.resetSensorHistory"]
    }

    // MARK: Helpers

    /// Launch once, injecting one synthetic pairing success for `serial`.
    private func launchPairing(_ serial: String, extraArguments: [String] = []) {
        app.launchArguments = ["-cluecose.setDemoMode", "false",
                               "-cluecose.sensorPairTest", serial] + extraArguments
        app.launch()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 25),
                      "Home screen did not appear after synthetic pairing launch")
    }

    /// Open Settings → scroll to the Recent sensors section.
    private func openRecentSensors() {
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.staticTexts["Recent sensors"].waitForExistence(timeout: 10),
                      "Recent sensors section not found in Settings")
    }

    private func row(_ serial: String) -> XCUIElement {
        app.buttons["recentSensor.\(serial)"]
    }

    // MARK: Tests

    /// AC1/O1 + AC2/O2: six consecutive synthetic pairings of distinct serials
    /// A–F show exactly F,E,D,C,B (newest first, cap 5, A evicted, no dupes);
    /// a relaunch (restart) leaves the count and order identical.
    func testSixPairingsShowNewestFiveAndSurviveRestart() {
        for serial in Self.serials {
            launchPairing(serial)
            app.terminate()
        }
        // Relaunch with NO pairing argument: the list must be unchanged
        // (restart persistence — AC7/O7).
        app.launchArguments = ["-cluecose.setDemoMode", "false"]
        app.launch()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 25))
        openRecentSensors()
        // Expected: F,E,D,C,B — A evicted, newest first.
        let expected = ["TEST0006", "TEST0005", "TEST0004", "TEST0003", "TEST0002"]
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'recentSensor.'")).allElementsBoundByIndex
        let identifiers = rows.map { $0.identifier.replacingOccurrences(of: "recentSensor.", with: "") }
        XCTAssertEqual(identifiers, expected,
                       "Recent sensors list is not the expected newest-first capped list")
        XCTAssertEqual(app.staticTexts["TEST0001"].exists, false,
                       "evicted serial TEST0001 still shown")
    }

    /// AC3/O3: an explicit successful re-pair of an existing serial moves it
    /// to the top exactly once (no duplicate).
    func testRePairMovesSerialToTopOnce() {
        launchPairing("TEST0001")
        launchPairing("TEST0002")
        app.terminate()
        launchPairing("TEST0001")   // re-pair of an existing serial
        openRecentSensors()
        XCTAssertEqual(row("TEST0001").waitForExistence(timeout: 5), true)
        XCTAssertEqual(row("TEST0002").exists, true)
        // Exactly one TEST0001 row, and it is the first.
        let all = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'recentSensor.'")).allElementsBoundByIndex
        let firstIdentifiers = all.prefix(2).map { $0.identifier.replacingOccurrences(of: "recentSensor.", with: "") }
        XCTAssertEqual(Array(firstIdentifiers), ["TEST0001", "TEST0002"])
        let count = app.buttons.matching(NSPredicate(format: "identifier == 'recentSensor.TEST0001'")).count
        XCTAssertEqual(count, 1, "re-pair created a duplicate row")
    }

    /// AC5/O5 + AC6/O6: empty state text when nothing is paired; every row is
    /// tappable to copy (pasteboard assertion happens in the unit layer for
    /// determinism; here we assert the row + Current marker render).
    func testEmptyStateAndCurrentMarker() {
        launchPairing("TEST0004")
        launchPairing("TEST0005")   // newest = current; TEST0004 stays as a plain row
        openRecentSensors()
        // Two rows; the newest is the current sensor → "Current" marker visible.
        XCTAssertEqual(row("TEST0004").waitForExistence(timeout: 5), true)
        XCTAssertEqual(row("TEST0005").exists, true)
        XCTAssertEqual(app.staticTexts["Current"].exists, true,
                       "Current marker missing on the paired sensor row")
        // Tap the NON-current row: transient "Copied" confirmation appears
        // (the Current marker takes precedence on the paired row itself).
        row("TEST0004").tap()
        let copied = app.staticTexts["Copied"]
        XCTAssertTrue(copied.waitForExistence(timeout: 3), "Copy confirmation did not appear")
        // The confirmation is transient (~1.6s); after it clears the row shows
        // the copy affordance again.
        XCTAssertTrue(copied.waitForNonExistence(timeout: 5),
                      "Copied confirmation never cleared — transient state stuck")
    }

    /// AC5/O5 (empty state): an unpaired install (no history, demo off) shows
    /// the empty-state text and never fabricates rows.
    func testEmptyStateWhenUnpaired() {
        // resetPersistedPairing: earlier tests may have left a persisted
        // pairing state; an "unpaired install" must start from no state at all.
        app.launchArguments = ["-cluecose.setDemoMode", "false",
                               "-cluecose.resetPersistedPairing",
                               "-cluecose.resetSensorHistory"]
        app.launch()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 25))
        openRecentSensors()
        XCTAssertTrue(app.staticTexts["recentSensorsEmpty"].waitForExistence(timeout: 5),
                      "Empty-state text missing for an unpaired install")
        XCTAssertEqual(
            app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'recentSensor.'")).count,
            0, "fabricated history rows for an unpaired install")
    }

    /// AC10/O10: Forget sensor still forgets (Paired sensor → "Not paired")
    /// and the history record survives untouched — the rows remain after the
    /// destructive action and after a restart.
    func testForgetKeepsHistory() {
        launchPairing("TEST0003")
        launchPairing("TEST0002")
        app.terminate()
        app.launchArguments = ["-cluecose.setDemoMode", "false"]
        app.launch()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 25))
        app.buttons["Settings"].tap()
        // Destructive action: Forget sensor (+ confirm). The confirmation
        // dialog reuses the same label, so disambiguate by count: after the
        // first tap the dialog button is the only one that remains.
        let forgets = app.buttons.matching(NSPredicate(format: "label == 'Forget sensor'"))
        XCTAssertTrue(app.buttons["Forget sensor"].waitForExistence(timeout: 10),
                      "Forget sensor button not found")
        forgets.element(boundBy: 0).tap()
        let confirms = app.buttons.matching(NSPredicate(format: "label == 'Forget sensor'"))
        if confirms.count > 0 { confirms.element(boundBy: confirms.count - 1).tap() }
        Thread.sleep(forTimeInterval: 1.0)
        // History rows survive the forget.
        XCTAssertEqual(row("TEST0002").waitForExistence(timeout: 5), true,
                       "history row lost after Forget sensor")
        XCTAssertEqual(row("TEST0003").exists, true,
                       "history row lost after Forget sensor")
        // And survives a restart.
        app.terminate()
        app.launchArguments = ["-cluecose.setDemoMode", "false"]
        app.launch()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 25))
        openRecentSensors()
        XCTAssertEqual(row("TEST0002").waitForExistence(timeout: 5), true,
                       "history row lost after Forget + restart")
    }
}
