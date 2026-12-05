//
//  FoodEngineRouter.swift
//  Cluecose
//
//  The engine switch: decides WHICH nutrition-estimation engine runs for a
//  given estimate — the on-device Apple Foundation Models client
//  (`AFMFoodClient`, free/private/no key) or the remote OpenAI-compatible
//  client (`FoodLLMClient`). It conforms to the same `FoodEstimating`
//  protocol both engines do, so `FoodLogModel` swaps to it with a one-line
//  default change and the whole save/analysis flow is untouched.
//
//  Policy (per docs/foundation-models-eval-plan.md §6):
//  • "On-device"  → try AFM; if the model is unavailable on this device or
//    the call fails, fall through to the never-invent-values LOCAL empty
//    estimate. The meal (text AND photos) NEVER leaves the phone on this
//    choice — that is what "On-device" means to the user.
//  • "Remote"     → straight to the endpoint (today's behavior).
//  A fresh install defaults to "Remote" — the bundled key + endpoint is the
//  proven engine; the user opts into the on-device path from Settings.
//
//  The choice is user-visible and persisted; the availability STATE
//  (eligible hardware + Apple Intelligence on + model ready) is shown next
//  to the switch so a greyed-out choice has an explanation.
//

import Foundation
import CluecoseCore
#if canImport(FoundationModels)
import FoundationModels
#endif

enum FoodEngine: String, CaseIterable, Identifiable {
    case onDevice = "on-device"
    case remote = "remote"
    /// No model at all — meals save with empty macro rows for manual entry.
    case off = "off"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .onDevice: "On-device"
        case .remote: "Remote"
        case .off: "Off"
        }
    }
}

final class FoodEngineRouter: FoodEstimating, @unchecked Sendable {
    /// The real router: the shipped on-device + remote clients. Tests build
    /// their own instance with injected stubs.
    static let shared = FoodEngineRouter()

    /// The engines the router delegates to. Injectable for unit tests; the
    /// shared instance uses the real clients.
    private let onDevice: FoodEstimating
    private let remote: FoodEstimating

    init(onDevice: FoodEstimating = AFMFoodClient.shared,
         remote: FoodEstimating = FoodLLMClient.shared) {
        self.onDevice = onDevice
        self.remote = remote
    }

    private static let choiceKey = "cluecose.food.engine"

    /// The user's engine choice. The picker writes this; read fresh on every
    /// call (mirrors `FoodLLMConfig.load()` — settings edits apply at once).
    static var choice: FoodEngine {
        get {
            FoodEngine(rawValue: UserDefaults.standard.string(forKey: choiceKey) ?? "") ?? .remote
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: choiceKey)
        }
    }

    /// Whether the on-device model can be used RIGHT NOW on this device.
    /// Drives the picker's disabled state + its status line. Checked against
    /// the live `SystemLanguageModel` state, so it reflects Apple
    /// Intelligence being turned on/off and the model finishing its download.
    static var onDeviceAvailable: Bool {
        guard #available(iOS 26.0, *) else { return false }
        return SystemLanguageModel.default.availability == .available
    }

    /// One-line status for the settings UI next to the switch.
    static var onDeviceStatus: String {
        guard #available(iOS 26.0, *) else { return "This iOS version doesn't support on-device" }
        switch SystemLanguageModel.default.availability {
        case .available:
            return "Available on this device"
        case .unavailable(let reason):
            return "Unavailable: \(reason)"
        @unknown default:
            return "Unavailable"
        }
    }

    // MARK: FoodEstimating

    func estimate(_ request: NutritionPrompt.Request,
                  photos: [Data]) async throws -> NutritionPrompt.Estimate {
        switch Self.choice {
        case .off:
            // No engine at all: meals save with empty macro rows for manual
            // entry (the model marks the estimate blank, not fabricated).
            return fallbackEstimateFor(request)
        case .remote:
            return try await remote.estimate(request, photos: photos)
        case .onDevice:
            do {
                clog("FOOD: estimating on-device (Apple Intelligence) — \(request.description.prefix(40))")
                return try await onDevice.estimate(request, photos: photos)
            } catch {
                // The user picked "On-device" — that choice means photos and
                // meal text NEVER leave the phone, so a failed on-device call
                // falls through to the LOCAL empty estimate (manual entry),
                // never to the remote engine. (The old remote fall-through
                // uploaded the meal photo despite the explicit choice.)
                clog("FOOD: on-device estimate failed (\(error.localizedDescription)) — falling back to the local empty estimate (no upload, per the On-device choice)")
                return fallbackEstimateFor(request)
            }
        }
    }

    func fallbackEstimate(description: String,
                          serving: String?,
                          context: String?) -> NutritionPrompt.Estimate {
        // Both engines agree on the empty-estimate shape; use the local one
        // (no network, no key needed).
        AFMFoodClient.shared.fallbackEstimate(description: description,
                                              serving: serving,
                                              context: context)
    }

    /// An empty estimate built directly from a request (used for the "Off"
    /// engine — manual entry, nothing to call).
    private func fallbackEstimateFor(_ request: NutritionPrompt.Request) -> NutritionPrompt.Estimate {
        NutritionPrompt.Estimate(
            description: request.description.isEmpty ? nil : request.description,
            citations: []
        )
    }
}
