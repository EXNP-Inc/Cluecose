//
//  FoodEngineRouterTests.swift
//  CluecoseTests
//
//  The engine switch's routing contract (docs/foundation-models-eval-plan.md
//  §6): the choice is persisted, "remote" goes straight to the endpoint,
//  "on-device" tries the on-phone model and — when it can't — falls back to
//  the LOCAL empty estimate (the meal never leaves the phone on this choice),
//  and "off" returns an empty (never fabricated) estimate. Engines are
//  injected, so this is pure — no model, no network.
//

import XCTest
import CluecoseCore
@testable import Cluecose

@MainActor
final class FoodEngineRouterTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "cluecose.foodenginerouter.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults?.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        // The choice is stored in the STANDARD defaults (like the shipped
        // app); clear it so the test doesn't leak the engine choice into a
        // later run of the real app.
        UserDefaults.standard.removeObject(forKey: "cluecose.food.engine")
        defaults?.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    private var request: NutritionPrompt.Request {
        NutritionPrompt.Request(description: "two slices of toast with butter", mode: .manual)
    }

    private let ok = StubEstimator(estimate: NutritionPrompt.Estimate(
        caloriesKcal: 300, proteinG: 10, carbsG: 45, fibreG: 4, fatG: 10,
        saturatedFatG: 4, sodiumMg: 300, caffeineMg: 0, alcoholG: 0,
        description: nil, citations: []))
    private let failing = FailingEstimator()

    // MARK: Choice persistence

    /// A fresh install (no stored choice) defaults to Remote — the proven
    /// engine with the built-in key. The user opts into on-device manually.
    func testFreshInstallDefaultsToRemote() async {
        let router = FoodEngineRouter(onDevice: ok, remote: ok)
        // The default is encoded in the static accessor's fallback.
        XCTAssertEqual(FoodEngineRouter.choice, .remote)
        // Routing: "remote" → the remote engine is called, on-device is not.
        let remoteOnly = StubEstimator(estimate: NutritionPrompt.Estimate(description: "r"))
        let onNever = StubEstimator(estimate: NutritionPrompt.Estimate(description: "o"))
        let r = FoodEngineRouter(onDevice: onNever, remote: remoteOnly)
        FoodEngineRouter.choice = .remote
        _ = try? await r.estimate(request, photos: [])
        XCTAssertEqual(remoteOnly.calls, 1)
        XCTAssertEqual(onNever.calls, 0)
    }

    /// The choice round-trips through UserDefaults (the settings picker
    /// writes it; the router reads it fresh per call).
    func testChoicePersistsAcrossInstances() {
        FoodEngineRouter.choice = .off
        XCTAssertEqual(FoodEngineRouter.choice, .off)
        FoodEngineRouter.choice = .onDevice
        XCTAssertEqual(FoodEngineRouter.choice, .onDevice)
    }

    // MARK: Routing

    /// "on-device" uses the on-phone model when it can.
    func testOnDeviceChoiceUsesOnDeviceEngine() async {
        let on = StubEstimator(estimate: NutritionPrompt.Estimate(caloriesKcal: 111))
        let remote = StubEstimator(estimate: NutritionPrompt.Estimate(caloriesKcal: 222))
        let router = FoodEngineRouter(onDevice: on, remote: remote)
        FoodEngineRouter.choice = .onDevice
        let est = try! await router.estimate(request, photos: [])
        XCTAssertEqual(est.caloriesKcal, 111)
        XCTAssertEqual(on.calls, 1)
        XCTAssertEqual(remote.calls, 0)
    }

    /// "on-device" NEVER falls through to remote: when the on-phone model
    /// fails (unavailable device, text-only photo on 26.x, guardrail, …),
    /// the meal stays local — an empty (never fabricated) estimate — because
    /// the user explicitly chose on-device. Uploading the photo to the remote
    /// endpoint would violate that choice.
    func testOnDeviceFallsBackToLocalEmptyEstimateOnFailure() async {
        let remote = StubEstimator(estimate: NutritionPrompt.Estimate(caloriesKcal: 222))
        let router = FoodEngineRouter(onDevice: failing, remote: remote)
        FoodEngineRouter.choice = .onDevice
        let est = try! await router.estimate(request, photos: [])
        // Local empty estimate: description kept, nutrients blank, remote
        // never called (no upload).
        XCTAssertEqual(est.description, "two slices of toast with butter")
        XCTAssertNil(est.caloriesKcal)
        XCTAssertNil(est.carbsG)
        XCTAssertEqual(remote.calls, 0)
    }

    /// "off" returns an estimate with the meal's own description but BLANK
    /// nutrient rows (manual entry) — no engine is called, nothing is
    /// fabricated.
    func testOffReturnsEmptyEstimateWithDescription() async {
        let on = StubEstimator(estimate: NutritionPrompt.Estimate(caloriesKcal: 111))
        let remote = StubEstimator(estimate: NutritionPrompt.Estimate(caloriesKcal: 222))
        let router = FoodEngineRouter(onDevice: on, remote: remote)
        FoodEngineRouter.choice = .off
        let est = try! await router.estimate(request, photos: [])
        // Description preserved (the user's own text); every nutrient blank.
        XCTAssertEqual(est.description, "two slices of toast with butter")
        XCTAssertEqual(est.caloriesKcal, nil)
        XCTAssertEqual(est.carbsG, nil)
        XCTAssertEqual(est.sodiumMg, nil)
        XCTAssertEqual(on.calls, 0)
        XCTAssertEqual(remote.calls, 0)
    }

    /// "off" with an empty description yields a fully empty estimate.
    func testOffEmptyDescriptionIsFullyEmpty() async {
        let router = FoodEngineRouter(onDevice: failing, remote: failing)
        FoodEngineRouter.choice = .off
        let empty = NutritionPrompt.Request(description: "", mode: .manual)
        let est = try! await router.estimate(empty, photos: [])
        XCTAssertTrue(est.isEmpty)
        XCTAssertNil(est.description)
    }

    /// The router's fallback (used by FoodLogModel's catch) is the
    /// never-fabricate shape: the user's description + blank nutrient rows,
    /// independent of the chosen engine.
    func testFallbackEstimateIsBlank() {
        let router = FoodEngineRouter(onDevice: ok, remote: ok)
        let fb = router.fallbackEstimate(description: "salad", serving: "large", context: nil)
        XCTAssertEqual(fb.description, "salad")
        XCTAssertEqual(fb.caloriesKcal, nil)
        XCTAssertEqual(fb.carbsG, nil)
        XCTAssertEqual(fb.sodiumMg, nil)
    }
}
