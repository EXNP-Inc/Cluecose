//
//  FoodEngineSwitchUITests.swift
//  CluecoseUITests
//
//  The "local models" / engine switch in Settings (Nutrition analysis):
//  On-device (Apple Intelligence) / Remote / Off. This test opens Settings
//  from the gear in the home header, scrolls to the Nutrition analysis
//  section, and asserts the three engine segments are present — the guard
//  against the switch regressing out of Settings. Runs in demo mode (default
//  on the simulator) so the home screen renders without a sensor.
//
//  Run with:
//    xcodebuild test -project Cluecose.xcodeproj -scheme CluecoseUITests \
//      -destination 'platform=iOS Simulator,name=iPhone 17' \
//      -derivedDataPath build/dd-sim CODE_SIGNING_ALLOWED=NO
//

import XCTest

final class FoodEngineSwitchUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        super.setUp()
        app = XCUIApplication()
        continueAfterFailure = false
    }

    private func dumpTree(_ label: String) {
        let path = "/tmp/cluecose-uitest-\(label).txt"
        try? app.debugDescription.write(toFile: path, atomically: true, encoding: .utf8)
    }

    /// The Engine segmented control (On-device / Remote / Off) is present in
    /// Settings → Nutrition analysis.
    func testEngineSwitchIsVisibleInSettings() {
        app.launchArguments = []
        app.launch()

        // Open Settings from the gear in the home header.
        let settings = app.buttons["Settings"]
        XCTAssertTrue(
            settings.waitForExistence(timeout: 25),
            "Settings gear not found on the home screen (25 s timeout)"
        )
        settings.tap()

        // The engine segments live in the Nutrition analysis section, which
        // is below the Sensor / Data / Demo mode sections — scroll the sheet
        // until they are in the accessibility tree (SwiftUI List is lazy).
        var found = false
        for _ in 0..<6 {
            if app.buttons["On-device"].exists {
                found = true
                break
            }
            // Scroll whatever is scrollable: the settings sheet's List.
            let sheet = app.sheets.firstMatch
            if sheet.exists {
                sheet.swipeUp()
            } else {
                app.swipeUp()
            }
            Thread.sleep(forTimeInterval: 0.5)
        }

        if !found {
            dumpTree("settings")
            XCTFail("Engine switch not found in Settings; accessibility tree dumped to /tmp/cluecose-uitest-settings.txt")
        }
        XCTAssertTrue(app.buttons["Remote"].exists, "Remote engine segment missing in Settings")
        XCTAssertTrue(app.buttons["Off"].exists, "Off engine segment missing in Settings")
    }
}
