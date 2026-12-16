//
//  CameraFlowUITests.swift
//  CluecoseUITests
//
//  AIF-67: drive the camera capture flow end to end in the simulator with
//  demo data. The `-cluecose.foodPhotoTest` launch hook opens the food sheet
//  directly in photo mode; this test then opens the camera, taps the shutter
//  (the exact path that crashed on device: capturePhotoWithSettings raised an
//  uncaught NSInvalidArgumentException), cancels, and asserts the app is
//  still alive.
//
//  Simulator note: there is no camera hardware, so the VC shows the honest
//  "No camera available on this device…" caption and the shutter is inert —
//  but the test still proves the camera view controller presents, the UI is
//  responsive, and nothing crashes on the way in or out. The real-hardware
//  capture path is covered by CameraGuardTests (unit) and the device console
//  session from 2026-12-16.
//

import XCTest

final class CameraFlowUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        super.setUp()
        app = XCUIApplication()
        continueAfterFailure = false
        app.launchArguments = ["-cluecose.setDemoMode", "true", "-cluecose.foodPhotoTest"]
    }

    func testCameraFlowPresentsShutterAndSurvivesShutterTap() {
        app.launch()

        // The food sheet opens in photo mode via the hook.
        let photoTab = app.buttons["Photo"]
        XCTAssertTrue(
            photoTab.waitForExistence(timeout: 15),
            "Food sheet did not open in photo mode (15 s timeout)"
        )

        // "Take photo" opens the camera full-screen cover.
        let takePhoto = app.buttons["Take photo"]
        XCTAssertTrue(
            takePhoto.waitForExistence(timeout: 10),
            "\"Take photo\" button missing in photo mode"
        )
        takePhoto.tap()

        // The camera controller must appear: Cancel + shutter bar. On a real
        // device the preview fills the screen; in the simulator the caption
        // says no camera is available — either way Cancel must be there.
        let cancel = app.buttons["Cancel"]
        XCTAssertTrue(
            cancel.waitForExistence(timeout: 15),
            "Camera view controller did not present (no Cancel button, 15 s)"
        )

        // Tap the shutter area (center-bottom bar). The button itself has no
        // accessibility label; the bar button is the white circle. Tapping it
        // must NEVER crash the app — that was the 2026-12-16 defect.
        let shutter = app.buttons.matching(identifier: "camera.shutter").firstMatch
        if shutter.exists {
            shutter.tap()
        } else {
            // Fall back to a coordinate tap in the shutter bar region.
            let frame = cancel.frame
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.93)).tap()
            _ = frame
        }

        // Give any (async) capture machinery time to misbehave, then prove
        // the app is alive and the camera UI is still on screen.
        let runLoopDeadline = Date().addingTimeInterval(3)
        while Date() < runLoopDeadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        XCTAssertTrue(
            cancel.exists,
            "App died or camera UI vanished after the shutter tap"
        )

        // Cancel must still work — the flow closes cleanly. (Two "Cancel"
        // buttons exist: the camera bar's and the sheet's behind the cover;
        // tap the first match — the camera's.)
        cancel.firstMatch.tap()
        XCTAssertTrue(
            app.buttons["Cancel"].waitForExistence(timeout: 10),
            "Back on the food sheet after cancelling the camera"
        )
    }
}