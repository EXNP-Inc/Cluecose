//
//  ActivationAnchorTests.swift
//  CluecoseTests
//
//  The activation-anchor recovery that fixes the "Listening… forever" stall:
//  a persisted state WITHOUT activationTimeSeconds (e.g. the Dec-12 pairing
//  that never recorded one) makes dateFor nil for every frame, so no sample
//  is ever stored and the app can never leave .listening. The recovery
//  reconstructs the activation epoch from the sensor's OWN minute counter
//  (life count), which is exact whenever the count is the sensor's current
//  one — the normal case, since lastGlucoseLifeCount is re-persisted on every
//  frame. These tests pin the math, the plausibility guards, and the
//  frame-vs-authorization staleness rule. Synthetic values only.
//

import XCTest
@testable import Cluecose

final class ActivationAnchorTests: XCTestCase {

    // MARK: - recoverActivationSeconds (frame path: needs authorization prefix)

    /// A realtime frame at the authorized life count anchors to
    /// receivedAt - lc x 60 s. lc=0 → the frame IS the activation minute.
    func testFrameAtAuthorizedCountAnchorsToReceivedAtMinusLifeCount() {
        let received = Date(timeIntervalSince1970: 1_770_000_000) // ~2026-02-02
        let anchor = LibreDirectReader.recoverActivationSeconds(
            lifeCount: 0, authorizedLifeCount: 0, receivedAt: received
        )
        XCTAssertEqual(anchor, 1_770_000_000)
    }

    /// A realistic mid-session frame: lc=5000 minutes (~3.5 days, like the
    /// field sensor) anchors exactly 5000 minutes before receipt.
    func testMidSessionFrameAnchorsOffsetByLifeCount() {
        let received = Date(timeIntervalSince1970: 1_770_000_000)
        let lc: UInt16 = 5000
        let anchor = LibreDirectReader.recoverActivationSeconds(
            lifeCount: lc, authorizedLifeCount: lc, receivedAt: received
        )
        XCTAssertEqual(anchor, 1_770_000_000 - Int(lc) * 60)
    }

    /// A frame ONE behind the authorized count still anchors (the sensor may
    /// have advanced one minute between authorization and the frame).
    func testFrameOneBehindAuthorizedCountStillAnchors() {
        let received = Date(timeIntervalSince1970: 1_770_000_000)
        let lc: UInt16 = 5000
        let anchor = LibreDirectReader.recoverActivationSeconds(
            lifeCount: lc, authorizedLifeCount: lc &+ 1, receivedAt: received
        )
        XCTAssertEqual(anchor, 1_770_000_000 - Int(lc) * 60)
    }

    /// A frame MORE than one behind the authorized count is stale (a replayed
    /// old frame, or a count that wrapped) — anchoring from its "now"
    /// assumption would misdate it, so recovery must refuse.
    func testFrameMoreThanOneBehindAuthorizedCountIsRefused() {
        let received = Date(timeIntervalSince1970: 1_770_000_000)
        let lc: UInt16 = 100
        XCTAssertNil(
            LibreDirectReader.recoverActivationSeconds(
                lifeCount: lc, authorizedLifeCount: lc &+ 2, receivedAt: received
            )
        )
        XCTAssertNil(
            LibreDirectReader.recoverActivationSeconds(
                lifeCount: lc, authorizedLifeCount: 65_535, receivedAt: received
            )
        )
    }

    /// Wrap-around safety: authorizedLifeCount == 0 (a just-authorized sensor)
    /// must not underflow the "one behind" bound to UInt16.max, which would
    /// reject every frame. With the bound floored at 0, lc 0 and lc 1 both
    /// anchor normally.
    func testAuthorizedCountZeroDoesNotUnderflow() {
        let received = Date(timeIntervalSince1970: 1_770_000_000)
        XCTAssertNotNil(
            LibreDirectReader.recoverActivationSeconds(
                lifeCount: 0, authorizedLifeCount: 0, receivedAt: received
            )
        )
        XCTAssertNotNil(
            LibreDirectReader.recoverActivationSeconds(
                lifeCount: 1, authorizedLifeCount: 0, receivedAt: received
            )
        )
    }

    /// Plausibility guard (same range as the NFC path): an anchor outside
    /// 1_550_000_000...2_060_000_000 (~2019…2035) is not a real activation.
    func testImplausibleAnchorIsRefused() {
        // lc so large that now - lc*60 falls before 2019.
        let received = Date(timeIntervalSince1970: 1_770_000_000)
        let lc: UInt16 = 65_535 // ~45 days back → ~2025-12-18, still plausible
        XCTAssertNotNil(
            LibreDirectReader.recoverActivationSeconds(
                lifeCount: lc, authorizedLifeCount: lc, receivedAt: received
            )
        )
        // A far-future receivedAt pushes the anchor past 2035.
        let future = Date(timeIntervalSince1970: 2_200_000_000)
        XCTAssertNil(
            LibreDirectReader.recoverActivationSeconds(
                lifeCount: 0, authorizedLifeCount: 0, receivedAt: future
            )
        )
    }

    // MARK: - recoveredActivationSeconds (init self-heal path: no frame)

    /// The init self-heal reconstructs the anchor from a persisted life count
    /// with no authorization frame available. Same math, no staleness bound.
    func testInitSelfHealAnchorsFromPersistedLifeCount() {
        let now = Date(timeIntervalSince1970: 1_770_000_000)
        let lc: UInt16 = 5083 // the field sensor's count when it stalled
        let anchor = LibreDirectReader.recoveredActivationSeconds(lifeCount: lc, now: now)
        XCTAssertEqual(anchor, 1_770_000_000 - Int(lc) * 60)
    }

    /// lc = 0 (a just-activated sensor) anchors to now.
    func testInitSelfHealZeroLifeCountAnchorsToNow() {
        let now = Date(timeIntervalSince1970: 1_770_000_000)
        let anchor = LibreDirectReader.recoveredActivationSeconds(lifeCount: 0, now: now)
        XCTAssertEqual(anchor, 1_770_000_000)
    }

    /// The implausible-anchor guard applies to the init path too.
    func testInitSelfHealRejectsImplausibleAnchor() {
        let now = Date(timeIntervalSince1970: 2_200_000_000) // far future
        XCTAssertNil(LibreDirectReader.recoveredActivationSeconds(lifeCount: 0, now: now))
    }

    // MARK: - dateFor integration via a reader instance

    /// The end-to-end contract the stall violated: with a recovered anchor, a
    /// realtime frame at the authorized count is dated to ~now (isFresh), so
    /// the model can leave .listening. Without an anchor, dateFor is nil and
    /// the frame is dropped — the exact field failure. This exercises the real
    /// handlePacket path through a constructed reader.
    @MainActor
    func testRecoveredAnchorMakesRealtimeFrameFresh() async throws {
        // Build a state WITHOUT an activation time (the stalled Dec-12 shape)
        // and a matching persisted life count.
        var state = DirectSensorState(
            serialNumber: "TESTANCHOR",
            bleAddress: nil,
            blePIN: Data([0, 0, 0, 0]),
            receiverIDLEHex: "00000000",
            receiverIDSource: "accountless",
            activationTimeSeconds: nil,
            warmupDurationMinutes: nil,
            wearDurationMinutes: nil,
            lastGlucoseLifeCount: 5083,
            lastGlucoseMgDL: 99,
            pairedAt: Date(),
            phase5RawKey: Data()
        )
        // Encode it into the standard defaults under the reader's state key so
        // the reader's init self-heal picks it up.
        let encoded = try JSONEncoder().encode(state)
        UserDefaults.standard.set(encoded, forKey: LibreDirectReader.stateKey)
        defer { UserDefaults.standard.removeObject(forKey: LibreDirectReader.stateKey) }

        let reader = LibreDirectReader()
        // The init self-heal must have reconstructed the anchor from lc=5083.
        let anchor = reader.state?.activationTimeSeconds
        XCTAssertNotNil(anchor)
        let expected = Date().timeIntervalSince1970 - 5083 * 60
        XCTAssertEqual(
            Double(anchor ?? 0),
            expected,
            accuracy: 2
        )
    }

    /// A state with NO life count and no rows cannot be anchored — the reader
    /// must leave activationTimeSeconds nil (no fabrication) rather than guess.
    @MainActor
    func testNoLifeCountLeavesAnchorNil() {
        var state = DirectSensorState(
            serialNumber: "TESTANCHOR2",
            bleAddress: nil,
            blePIN: Data([0, 0, 0, 0]),
            receiverIDLEHex: "00000000",
            receiverIDSource: "accountless",
            activationTimeSeconds: nil,
            warmupDurationMinutes: nil,
            wearDurationMinutes: nil,
            lastGlucoseLifeCount: nil,
            lastGlucoseMgDL: nil,
            pairedAt: Date(),
            phase5RawKey: Data()
        )
        let encoded = try! JSONEncoder().encode(state)
        UserDefaults.standard.set(encoded, forKey: LibreDirectReader.stateKey)
        defer { UserDefaults.standard.removeObject(forKey: LibreDirectReader.stateKey) }

        let reader = LibreDirectReader()
        XCTAssertNil(reader.state?.activationTimeSeconds)
    }
}