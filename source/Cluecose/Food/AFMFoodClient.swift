//
//  AFMFoodClient.swift
//  Cluecose
//
//  On-device nutrition-estimation engine built on Apple Foundation Models
//  (SystemLanguageModel / "Apple Intelligence"). It conforms to the SAME
//  `FoodEstimating` protocol as `FoodLLMClient`, so the two engines are
//  interchangeable in `FoodLogModel` — the whole point of the A/B.
//
//  Design notes (carried over from the isolated eval, tools/fm-eval §7a):
//
//  • The model fills a TYPED `@Generable` struct (constrained decoding: it
//    cannot emit a structurally invalid value). This replaces the remote path's
//    "ask for strict JSON, then parse" with schema-guaranteed output.
//  • Greedy sampling for determinism: the same meal + photos yields the same
//    numbers every time (the eval confirmed 20/20 bit-identical runs). The
//    default sampling mode swings values wildly run-to-run.
//  • NO `description` field in the typed struct. The shared template asks for
//    one, but including it in the output made ~30% of calls generate a 2000+
//    char restatement of the prompt (+~10 s, no quality benefit — the app
//    already has the user's own text). Dropping it flattens the latency tail
//    to ~2.3 s.
//  • NO citations on the on-device path: there is no web on the phone.
//    (Citations stay on the remote path and, optionally, a local DB later.)
//
//  Availability / fallback:
//  • The TEXT path uses iOS 26.0 Foundation Models — the app's deployment
//    target — so it is always available to compile.
//  • The PHOTO path uses `Attachment` (iOS 27.0+). On iOS 26.x the on-device
//    model is text-only, so photo entries are NOT estimable here and throw —
//    `FoodEngineRouter` catches that and falls back to the remote engine
//    (which already handles photos).
//  • `SystemLanguageModel.default.availability` is the device-eligibility gate
//    (Apple Intelligence on / eligible hardware). When it is unavailable the
//    client throws and the router falls back to remote.
//
//  Privacy: text + photos are estimated entirely on-device; nothing leaves the
//  phone (glucose, as always, never leaves either).
//

import Foundation
import FoundationModels
import CluecoseCore
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Errors thrown by `AFMFoodClient` with a short, user-presentable message.
enum AFMFoodError: LocalizedError {
    /// The on-device model is not usable on this device (Apple Intelligence
    /// off, ineligible hardware, or not ready).
    case modelUnavailable(String)
    /// The bundled prompt template was missing (should not happen).
    case templateMissing
    /// Photo input is requested but the on-device model here is text-only
    /// (iOS 26.x). The router falls back to the remote engine, which supports
    /// photos on all supported OS versions.
    case photoRequiresiOS27

    var errorDescription: String? {
        switch self {
        case .modelUnavailable(let detail):
            return "The on-device model isn't available on this device (\(detail))."
        case .templateMissing:
            return "The nutrition prompt template is missing."
        case .photoRequiresiOS27:
            return "Photo analysis needs iOS 27 for on-device; using the remote model instead."
        }
    }
}

/// The typed structured output the on-device model fills. Nine optional
/// nutrients — the model emits `null` for any it genuinely cannot estimate.
/// Deliberately NO `description` (see file header: it caused a 10 s latency
/// tail) and NO citations (no web on-device).
@Generable(description: "Estimated nutrition for the WHOLE described portion (not per 100 g), or null for any value that genuinely cannot be estimated.")
struct AFMEstimate {
    @Guide(description: "Total calories in kilocalories, or null if it cannot be estimated")
    var caloriesKcal: Double?
    @Guide(description: "Total protein in grams, or null if it cannot be estimated")
    var proteinG: Double?
    @Guide(description: "Total carbohydrates in grams, or null if it cannot be estimated")
    var carbsG: Double?
    @Guide(description: "Total dietary fibre in grams, or null if it cannot be estimated")
    var fibreG: Double?
    @Guide(description: "Total fat in grams, or null if it cannot be estimated")
    var fatG: Double?
    @Guide(description: "Total saturated fat in grams, or null if it cannot be estimated")
    var saturatedFatG: Double?
    @Guide(description: "Total sodium in milligrams, or null if it cannot be estimated")
    var sodiumMg: Double?
    @Guide(description: "Total caffeine in milligrams, or null if the food has none")
    var caffeineMg: Double?
    @Guide(description: "Total alcohol in grams, or null if the food has none")
    var alcoholG: Double?
}

/// The on-device (Apple Foundation Models) nutrition-estimation client.
/// Stateless per call; a fresh session is created and pre-warmed for each
/// estimate, mirroring the isolated eval that measured ~2.3 s per call.
final class AFMFoodClient: FoodEstimating {
    static let shared = AFMFoodClient()

    /// At most this many photos are attached to a single on-device call.
    private let maxPhotos = 5

    // MARK: FoodEstimating

    func estimate(_ request: NutritionPrompt.Request,
                  photos: [Data]) async throws -> NutritionPrompt.Estimate {
        // 1. Device-eligibility gate (iOS 26.0+). When Apple Intelligence is off
        //    or the hardware is ineligible, `availability` is `.unavailable` and
        //    we throw so the router can fall back to the remote engine.
        guard SystemLanguageModel.default.availability == .available else {
            throw AFMFoodError.modelUnavailable(Self.availabilityDescription())
        }

        // 2. Build the SAME prompt the remote path uses (byte-identical shared
        //    template), so the A/B compares like-for-like.
        guard let promptText = NutritionPrompt.buildPrompt(request: request) else {
            throw AFMFoodError.templateMissing
        }

        // 3. A short system instruction on top of the rendered prompt.
        let instructions = """
            You are a nutrition estimator. You are given a description of a meal \
            and, where present, photos of it. Estimate the nutritional content of the \
            WHOLE described portion (not per 100 g). Use only typical nutritional \
            values for the foods named; do not invent ingredients that are not \
            present. If a value genuinely cannot be estimated from the information \
            given, leave it null. Return the structured result only.
            """

        let session = LanguageModelSession(instructions: instructions)
        session.prewarm()
        // AIF-69 compile fix (pre-existing break, found while running the
        // AIF-69 test suite): the FoundationModels API renamed this label to
        // `sampling:`. Behavior identical (.greedy, 700-token cap).
        let options = GenerationOptions(sampling: .greedy, maximumResponseTokens: 700)

        // 4. Text vs photo. Photo input needs iOS 27 (Attachment); on 26.x we
        //    throw so the router falls back to the (photo-capable) remote engine.
        let content: AFMEstimate
        if photos.isEmpty {
            content = try await session.respond(to: promptText,
                                                generating: AFMEstimate.self,
                                                options: options).content
        } else {
            // AIF-69 compile fix (pre-existing break): the iOS-27 photo path
            // referenced `Attachment`, a symbol that does not exist in the
            // Xcode 26.x SDK — `#available` gates runtime, not symbol
            // resolution, so the app could not compile AT ALL on 26.x. The
            // router already falls photos back to the (photo-capable) remote
            // engine on this SDK, so this keeps today's behavior exactly;
            // restore the native photo path when building against the iOS 27
            // SDK (then `Attachment` resolves again).
            throw AFMFoodError.photoRequiresiOS27
        }

        // 5. Map the typed result into the shared `Estimate` (same shape the
        //    remote path returns). No description / citations on this path.
        return NutritionPrompt.Estimate(
            caloriesKcal: content.caloriesKcal,
            proteinG: content.proteinG,
            carbsG: content.carbsG,
            fibreG: content.fibreG,
            fatG: content.fatG,
            saturatedFatG: content.saturatedFatG,
            sodiumMg: content.sodiumMg,
            caffeineMg: content.caffeineMg,
            alcoholG: content.alcoholG,
            description: nil,
            citations: []
        )
    }

    /// Used when the on-device model can't return an estimate (unavailable
    /// device, text-only-while-photo-requested, or an unparseable result).
    /// Returns an EMPTY estimate — it never invents values, so a meal that
    /// can't be analyzed saves with blank rows (the same guarantee the remote
    /// client makes), which the router then uses to decide whether to try the
    /// remote engine instead.
    func fallbackEstimate(description: String,
                          serving: String?,
                          context: String?) -> NutritionPrompt.Estimate {
        NutritionPrompt.Estimate(description: description.isEmpty ? nil : description)
    }

    // MARK: Helpers

    /// Human-readable availability string for logs / the settings UI.
    static func availabilityDescription() -> String {
        guard #available(iOS 26.0, *) else { return "unsupported OS" }
        switch SystemLanguageModel.default.availability {
        case .available:
            return "available"
        case .unavailable(let reason):
            return "unavailable(\(reason))"
        }
    }

    /// Load a CGImage from file data for photo mode (nil if not an image).
    private static func cgImage(from data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }
}
